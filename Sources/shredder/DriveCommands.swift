import Darwin
import Foundation
import ShredKit

enum DrivesCommand {
    static func run(_ arguments: [String]) throws -> Int32 {
        let args = try ArgumentParser.parse(arguments, flags: ["--include-disk-images", "--all", "--json"], valued: [])
        let drives = DriveEnumerator.list(includeDiskImages: args.has("--include-disk-images"),
                                          inspector: VolumeInspector())
            .filter { args.has("--all") || !$0.identity.isInternal || $0.identity.isDiskImage }
        if args.has("--json") {
            try JSONOutput.print(drives)
            return ExitCode.ok
        }
        if drives.isEmpty {
            Terminal.out("No external drives connected.")
        }
        if !args.has("--all") {
            Terminal.out("(Internal drives aren't listed. To erase this Mac itself, use Erase All Content and Settings.)")
            Terminal.out()
        }
        for drive in drives {
            printDrive(drive)
            Terminal.out()
        }
        return ExitCode.ok
    }

    static func printDrive(_ drive: DriveInfo) {
        Terminal.out("\(drive.identity.bsdName)  \(drive.identity.displayName)")
        let media: String
        switch drive.media {
        case .rotational: media = "spinning hard disk"
        case .solidState: media = "flash (SSD, USB stick or card)"
        case .unknown: media = "type unknown (treated as flash)"
        }
        Terminal.out("  Type:     \(media)")
        if drive.volumes.isEmpty {
            Terminal.out("  Volumes:  none")
        }
        for volume in drive.volumes {
            let state = volume.isEncrypted ? "encrypted" : "not encrypted"
            Terminal.out("  Volume:   \(volume.name ?? volume.identifier) (\(volume.fsType ?? "unknown"), \(state))")
        }
        if drive.isTimeMachineDisk { Terminal.out("  NOTE:     This is a Time Machine backup disk") }
        if let refusal = drive.refusal { Terminal.out("  Can't be wiped: \(refusal)") }
    }
}

enum WipeDriveCommand {
    static func run(_ arguments: [String]) throws -> Int32 {
        let args = try ArgumentParser.parse(
            arguments,
            flags: ["--encrypted-since-first-use", "--declare-hdd", "--allow-disk-image", "--passphrase-stdin", "--json"],
            valued: ["--passes", "--verify", "--format", "--name", "--confirm"])
        guard args.positionals.count == 1 else { throw UsageError("wipe-drive needs one drive, like disk4 (see: shredder drives)") }
        var name = args.positionals[0]
        if name.hasPrefix("/dev/") { name = String(name.dropFirst(5)) }
        if name.hasPrefix("r") { name = String(name.dropFirst()) }

        var options = DriveWipeOptions()
        options.allowDiskImages = args.has("--allow-disk-image")
        options.encryptedSinceFirstUse = args.has("--encrypted-since-first-use")
        options.declaredRotational = args.has("--declare-hdd")
        if args.values["--passes"] != nil {
            let passes = try args.int("--passes", default: 1)
            guard (1...7).contains(passes) else { throw UsageError("--passes must be between 1 and 7") }
            options.passes = passes
        }
        if let verify = args.values["--verify"] {
            guard let mode = DriveVerifyMode(rawValue: verify) else { throw UsageError("--verify must be none, sample or full") }
            options.verify = mode
        }
        if let format = args.values["--format"] {
            switch format {
            case "none": options.reformat = .none
            case "apfs": options.reformat = .apfs
            case "apfs-encrypted": options.reformat = .apfsEncrypted
            case "exfat": options.reformat = .exfat
            default: throw UsageError("--format must be none, apfs, apfs-encrypted or exfat")
            }
        }
        if let volumeName = args.values["--name"] { options.volumeName = volumeName }

        let inspector = VolumeInspector()
        guard let drive = DriveEnumerator.describe(name, includeDiskImages: options.allowDiskImages, inspector: inspector) else {
            throw UsageError("No drive named \(name). See: shredder drives")
        }
        DrivesCommand.printDrive(drive)
        if let refusal = drive.refusal {
            Terminal.err("REFUSED: \(refusal)")
            return ExitCode.problems
        }
        if !drive.identity.isDiskImage && getuid() != 0 {
            Terminal.err("Wiping a whole drive needs admin rights. Run: sudo \(CommandLine.arguments.joined(separator: " "))")
            return ExitCode.problems
        }
        let media: MediaKind = drive.media == .unknown && options.declaredRotational ? .rotational : drive.media
        let passes = options.passes ?? DriveWiper.defaultPasses(media: media)
        Terminal.out()
        Terminal.out("Plan:")
        if drive.hasEncryptedVolumes { Terminal.out("  1. Delete encrypted volumes first (destroys their keys)") }
        Terminal.out("  - Overwrite all \(Terminal.bytes(drive.identity.mediaSize)) with random data, \(passes) pass(es)")
        Terminal.out("  - Check by reading back: \(options.verify.rawValue)")
        Terminal.out("  - Afterwards: \(options.reformat == .none ? "leave blank" : "format as \(options.reformat.rawValue)")")
        if options.reformat != .apfsEncrypted {
            Terminal.out("    Tip: --format apfs-encrypted makes every future deletion on this drive safe.")
        }
        let expected = DriveWiper.assurance(media: media, encryptedSinceFirstUse: options.encryptedSinceFirstUse,
                                            allEncrypted: drive.allVolumesEncrypted, isDiskImage: drive.identity.isDiskImage)
        PlanPrinter.printAssurance(expected, indent: "  ")
        if options.encryptedSinceFirstUse && !drive.allVolumesEncrypted {
            Terminal.out("  (--encrypted-since-first-use ignored: not every volume on the drive is encrypted)")
        }

        // Typed confirmation of the exact drive. --confirm diskN does the same for scripts.
        if let confirm = args.values["--confirm"] {
            guard confirm == drive.identity.bsdName else {
                Terminal.err("--confirm must name the drive exactly (\(drive.identity.bsdName)). Nothing was changed.")
                return ExitCode.aborted
            }
        } else {
            let prompt = "\nEVERYTHING on \(drive.identity.displayName) will be destroyed. Type \(drive.identity.bsdName) to continue: "
            guard let answer = Terminal.ask(prompt) else {
                Terminal.err("No terminal to confirm on. Use --confirm \(drive.identity.bsdName) in scripts.")
                return ExitCode.aborted
            }
            guard answer == drive.identity.bsdName else {
                Terminal.out("Cancelled. Nothing was changed.")
                return ExitCode.aborted
            }
        }

        if options.reformat == .apfsEncrypted {
            options.passphrase = try readNewPassphrase(fromStdin: args.has("--passphrase-stdin"))
        }

        let interrupt = InterruptFlag.install()
        let report = try DriveWiper(inspector: inspector).wipe(drive.identity, options: options,
                                                               progress: args.has("--json") ? nil : progressLine(),
                                                               isCancelled: { interrupt.isSet })
        ProgressLine.finish()
        if args.has("--json") {
            try JSONOutput.print(report)
        } else {
            Terminal.out(report.cancelled ? "Stopped." : "Done.")
            Terminal.out("  Written: \(Terminal.bytes(report.bytesWritten)) in \(report.passes) pass(es)")
            if let verified = report.verified {
                Terminal.out("  Read-back check (\(report.verifyMode.rawValue)): \(verified ? "passed" : "FAILED")")
            }
            if !report.cryptoErasedVolumes.isEmpty {
                Terminal.out("  Encrypted volumes deleted first: \(report.cryptoErasedVolumes.joined(separator: ", "))")
            }
            if let format = report.reformattedAs { Terminal.out("  Formatted as: \(format.rawValue)") }
            for note in report.notes { Terminal.out("  Note: \(note)") }
            PlanPrinter.printAssurance(report.assurance, indent: "  ")
        }
        return report.cancelled || report.verified == false ? ExitCode.problems : ExitCode.ok
    }

    static func readNewPassphrase(fromStdin: Bool) throws -> String {
        if fromStdin {
            let line = String(decoding: FileHandle.standardInput.readDataToEndOfFile(), as: UTF8.self)
                .split(separator: "\n").first.map(String.init) ?? ""
            guard line.count >= 8 else { throw UsageError("The password must be at least 8 characters") }
            return line
        }
        guard let first = readSecret("New password for the encrypted volume: "),
              let second = readSecret("Type it again: ") else {
            throw UsageError("No terminal to ask for a password on. Use --passphrase-stdin")
        }
        guard first == second else { throw UsageError("The passwords don't match. Nothing was changed.") }
        guard first.count >= 8 else { throw UsageError("The password must be at least 8 characters") }
        return first
    }

    /// Reads a line from the terminal without echoing it.
    static func readSecret(_ prompt: String) -> String? {
        var buffer = [CChar](repeating: 0, count: 1024)
        guard readpassphrase(prompt, &buffer, buffer.count, RPP_REQUIRE_TTY) != nil else { return nil }
        defer { buffer.withUnsafeMutableBytes { _ = memset($0.baseAddress!, 0, $0.count) } }
        return String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    static func progressLine() -> @Sendable (DriveWipeProgress) -> Void {
        let throttle = ProgressLine.Throttle()
        return { progress in
            guard throttle.shouldEmit() else { return }
            let text: String
            switch progress.phase {
            case .checking: text = "checking the drive"
            case .cryptoErase: text = "deleting encrypted volumes"
            case .unmounting: text = "unmounting"
            case .writing(let pass, let of): text = "pass \(pass)/\(of): \(Terminal.bytes(progress.done)) of \(Terminal.bytes(progress.total))"
            case .verifying: text = "checking: \(progress.done)/\(progress.total) samples"
            case .trimming: text = "TRIM"
            case .reformatting: text = "formatting"
            }
            FileHandle.standardError.write(Data("\r  \(Int(progress.fraction * 100))%  \(text)          ".utf8))
        }
    }
}

enum EncryptCheckCommand {
    static func run(_ arguments: [String]) throws -> Int32 {
        let args = try ArgumentParser.parse(arguments, flags: ["--json"], valued: [])
        let items = EncryptionGuard.check(inspector: VolumeInspector())
        if args.has("--json") {
            try JSONOutput.print(items)
            return ExitCode.ok
        }
        var problems = 0
        for item in items {
            let mark: String
            switch item.encrypted {
            case true?: mark = "OK     "
            case false?: mark = "NOT OK "
            case nil: mark = "UNKNOWN"
            }
            if item.encrypted != true { problems += 1 }
            Terminal.out("\(mark) \(item.name): \(item.detail)")
            if let advice = item.advice { Terminal.out("        \(advice)") }
        }
        if items.count == 1 { Terminal.out("(No external drives connected.)") }
        return problems == 0 ? ExitCode.ok : ExitCode.problems
    }
}
