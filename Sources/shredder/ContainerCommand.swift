import Darwin
import Foundation
import ShredKit

enum ContainerCommand {
    static let help = """
    shredder container <action>
      create <name> [--in FOLDER] [--size 1g]   Make an encrypted container (key stays on this Mac only)
      list                                      Show containers and whether they are open
      open <name>                               Open it (it appears in Finder)
      close <name> [--force]                    Close it
      move-in <name> <path>... [--yes]          Copy items in, check the copies, then shred the originals
      destroy <name> [--yes]                    Destroy it: Certain on any drive. Run with sudo to also purge
                                                snapshots that hold the key
    """

    static func run(_ arguments: [String]) throws -> Int32 {
        guard let action = arguments.first else {
            Terminal.out(help)
            return ExitCode.usage
        }
        let rest = Array(arguments.dropFirst())
        let environment = ShredEnvironment()
        let store = ContainerStore(user: environment.user, hardware: environment.hardware, inspector: environment.inspector)
        switch action {
        case "create": return try create(rest, store: store)
        case "list": return list(store)
        case "open":
            let record = try find(rest, store: store)
            let mount = try store.open(record)
            Terminal.out("Open at \(mount)")
            return ExitCode.ok
        case "close":
            let args = try ArgumentParser.parse(rest, flags: ["--force"], valued: [])
            let record = try find(args.positionals, store: store)
            try store.close(record, force: args.has("--force"))
            Terminal.out("Closed.")
            return ExitCode.ok
        case "move-in": return try moveIn(rest, store: store, environment: environment)
        case "destroy": return try destroy(rest, store: store, environment: environment)
        default:
            Terminal.out(help)
            return ExitCode.usage
        }
    }

    static func find(_ positionals: [String], store: ContainerStore) throws -> ContainerRecord {
        guard let name = positionals.first else { throw UsageError("Name the container") }
        guard let record = store.find(name) else { throw UsageError("No container named \(name). See: shredder container list") }
        return record
    }

    static func parseSize(_ text: String) throws -> Int64 {
        let lower = text.lowercased()
        let units: [(String, Int64)] = [("t", 1 << 40), ("g", 1 << 30), ("m", 1 << 20)]
        for (suffix, factor) in units where lower.hasSuffix(suffix) {
            if let value = Double(lower.dropLast()) { return Int64(value * Double(factor)) }
        }
        throw UsageError("Size must look like 500m, 10g or 1t")
    }

    static func create(_ arguments: [String], store: ContainerStore) throws -> Int32 {
        let args = try ArgumentParser.parse(arguments, flags: [], valued: ["--in", "--size"])
        guard let name = args.positionals.first else { throw UsageError("Name the container") }
        let folder = args.values["--in"] ?? store.user.homeDirectory
        let size = try parseSize(args.values["--size"] ?? "1g")
        Terminal.out("Creating an encrypted container (AES-256, grows as needed up to \(Terminal.bytes(size)))...")
        let record = try store.create(name: name, in: folder, size: size)
        Terminal.out("Created \(record.imagePath)")
        Terminal.out("Its key is stored only on this Mac. If this Mac is lost or erased, the container can't be opened.")
        if !store.isExcludedFromBackups() {
            Terminal.err("WARNING: couldn't exclude the key folder from Time Machine. Backups may hold keys, so destroying a container won't be Certain.")
        }
        Terminal.out("Open it with: shredder container open \(record.name)")
        return ExitCode.ok
    }

    static func list(_ store: ContainerStore) -> Int32 {
        let all = store.list()
        if all.isEmpty { Terminal.out("No containers. Create one with: shredder container create <name>") }
        for status in all {
            var state = status.isOpen ? "open at \(status.mountPoint!)" : "closed"
            if !status.imageExists { state = "image not found (drive disconnected?)" }
            if !status.keyPresent { state += ", KEY MISSING" }
            Terminal.out("\(status.record.name): \(state)")
            Terminal.out("  \(status.record.imagePath)")
        }
        return ExitCode.ok
    }

    static func moveIn(_ arguments: [String], store: ContainerStore, environment: ShredEnvironment) throws -> Int32 {
        let args = try ArgumentParser.parse(arguments, flags: ["--yes"], valued: [])
        guard args.positionals.count >= 2 else { throw UsageError("move-in needs a container and at least one item") }
        let record = try find(args.positionals, store: store)
        let outcome = try store.copyIn(Array(args.positionals.dropFirst()), to: record,
                                       safety: environment.user.safetyGuard())
        for problem in outcome.problems { Terminal.err("Skipped: \(problem)") }
        guard !outcome.verified.isEmpty else {
            Terminal.err("Nothing was moved.")
            return ExitCode.problems
        }
        Terminal.out("Copied and checked \(outcome.verified.count) item(s) into \(record.name). Now shredding the originals:")
        var shredArguments = outcome.verified
        if args.has("--yes") { shredArguments.insert("--yes", at: 0) }
        return try ShredCommand.run(["--hide-names"] + shredArguments)
    }

    static func destroy(_ arguments: [String], store: ContainerStore, environment: ShredEnvironment) throws -> Int32 {
        let args = try ArgumentParser.parse(arguments, flags: ["--yes"], valued: [])
        let record = try find(args.positionals, store: store)
        Terminal.out("Container: \(record.name)")
        Terminal.out("  \(record.imagePath)")
        Terminal.out("Destroying deletes its key. Nothing in it can ever be opened again, by anyone.")
        if getuid() != 0 {
            Terminal.out("Tip: run with sudo so local snapshots holding the key are purged too (needed for Certain).")
        }
        if !args.has("--yes") {
            guard let answer = Terminal.ask("Type the container's name to destroy it: ") else {
                Terminal.err("No terminal to confirm on. Use --yes in scripts.")
                return ExitCode.aborted
            }
            guard answer == record.name else {
                Terminal.out("Cancelled. Nothing was changed.")
                return ExitCode.aborted
            }
        }
        let shredder = environment.shredder(options: ShredOptions())
        let report = try store.destroy(record, purgeSnapshots: true) { imagePath in
            let result = shredder.execute(shredder.plan(paths: [imagePath]))
            return !POSIX.exists(imagePath) && result.problemCount == 0
        }
        Terminal.out("Destroyed. Key deleted: \(report.keyDestroyed ? "yes" : "no")")
        if !report.snapshotsPurged.isEmpty { Terminal.out("  Snapshots purged: \(report.snapshotsPurged.count)") }
        if !report.snapshotsRemaining.isEmpty { Terminal.out("  Snapshots still holding the key: \(report.snapshotsRemaining.count)") }
        Terminal.out("  Image removed: \(report.imageRemoved ? "yes" : "no")")
        for note in report.notes { Terminal.out("  Note: \(note)") }
        PlanPrinter.printAssurance(report.assurance, indent: "  ")
        return ExitCode.ok
    }
}
