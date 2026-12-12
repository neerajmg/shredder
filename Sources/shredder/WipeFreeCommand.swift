import Foundation
import ShredKit

enum WipeFreeCommand {
    static func run(_ arguments: [String]) throws -> Int32 {
        let args = try ArgumentParser.parse(arguments, flags: ["--yes", "--declare-hdd", "--json"],
                                            valued: ["--passes", "--churn"])
        guard args.positionals.count == 1 else {
            throw UsageError("wipe-free needs one path: the volume (or any folder on it)")
        }
        let inspector = VolumeInspector()
        let path = args.positionals[0]
        guard POSIX.exists(path) else { throw UsageError("No such item: \(path)") }
        let volume = try inspector.volume(forPath: path)
        var options = FreeSpaceWipeOptions()
        options.passes = try args.int("--passes", default: 1)
        guard (1...7).contains(options.passes) else { throw UsageError("--passes must be between 1 and 7") }
        if args.values["--churn"] != nil { options.churnEntries = try args.int("--churn", default: 0) }
        options.declaredRotational = args.has("--declare-hdd")

        Terminal.out("Volume:    \(volume.volumeName ?? volume.mountPoint)  (\(volume.summary))")
        if let refusal = FreeSpaceWiper.refusal(for: volume) {
            Terminal.err("REFUSED: \(refusal)")
            return ExitCode.problems
        }
        let free = FreeSpaceWiper.freeBytes(volume.mountPoint)
        Terminal.out("Free:      \(Terminal.bytes(free)) will be overwritten\(options.passes > 1 ? " \(options.passes) times" : "")")
        if volume.fsType == "hfs" { Terminal.out("Journal:   will be turned off and on to move it, so old entries get overwritten") }
        if volume.fsType == "apfs" { Terminal.out("Metadata:  many temporary entries will be created to overwrite old file names") }
        let expected = FreeSpaceWiper.assurance(after: volume, declaredRotational: options.declaredRotational,
                                                journalRelocated: true)
        PlanPrinter.printAssurance(expected, indent: "")
        Terminal.out("While it runs, the volume is completely full; other apps writing to it may fail.")

        if !args.has("--yes") {
            guard let answer = Terminal.ask("Type 'wipe' to start: ") else {
                Terminal.err("No terminal to confirm on. Use --yes to confirm in scripts.")
                return ExitCode.aborted
            }
            guard answer == "wipe" else {
                Terminal.out("Cancelled. Nothing was changed.")
                return ExitCode.aborted
            }
        }

        let interrupt = InterruptFlag.install()
        let report = try FreeSpaceWiper().wipe(volume, options: options,
                                               progress: args.has("--json") ? nil : WipeProgressLine.make(),
                                               isCancelled: { interrupt.isSet })
        ProgressLine.finish()
        if args.has("--json") {
            try JSONOutput.print(report)
        } else {
            Terminal.out(report.cancelled ? "Stopped." : "Done.")
            Terminal.out("  Written: \(Terminal.bytes(report.bytesWritten))")
            if report.churnedEntries > 0 { Terminal.out("  Metadata entries churned: \(report.churnedEntries)") }
            for note in report.notes { Terminal.out("  Note: \(note)") }
            PlanPrinter.printAssurance(report.assurance, indent: "  ")
        }
        return report.cancelled ? ExitCode.problems : ExitCode.ok
    }
}

enum WipeProgressLine {
    static func make() -> @Sendable (FreeSpaceProgress) -> Void {
        let throttle = ProgressLine.Throttle()
        return { progress in
            guard throttle.shouldEmit() else { return }
            let text: String
            switch progress.phase {
            case .journal: text = "moving the journal"
            case .filling: text = "filling: \(Terminal.bytes(progress.done)) of about \(Terminal.bytes(progress.total))"
            case .churning: text = "metadata: \(progress.done) of \(progress.total) entries"
            case .cleaningUp: text = "cleaning up"
            }
            FileHandle.standardError.write(Data("\r  \(Int(progress.fraction * 100))%  \(text)          ".utf8))
        }
    }
}
