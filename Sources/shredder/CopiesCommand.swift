import Darwin
import Foundation
import ShredKit

enum CopiesCommand {
    static func run(_ arguments: [String]) throws -> Int32 {
        let args = try ArgumentParser.parse(arguments, flags: ["--purge-snapshots", "--yes", "--json", "--hide-names"],
                                            valued: [])
        guard !args.positionals.isEmpty else { throw UsageError("copies needs at least one path") }
        let user = UserContext.current()
        let inspector = VolumeInspector()
        let finder = CopyFinder(inspector: inspector, homeDirectory: user.homeDirectory)
        let safety = user.safetyGuard()

        var results: [(path: String, volume: VolumeInfo, findings: [CopyFinding])] = []
        for raw in args.positionals {
            let absolute = raw.hasPrefix("/") ? raw : FileManager.default.currentDirectoryPath + "/" + raw
            let path = POSIX.resolveParent(absolute)
            guard POSIX.exists(path) else { throw UsageError("No such item: \(raw)") }
            let volume = try inspector.volume(forPath: path)
            let walked = try TreeWalker.postOrder(path)
            let birth = walked.entries.map(\.stat.birthDate).min() ?? Date()
            results.append((path, volume, finder.findCopies(path: path, volume: volume, earliestBirth: birth)))
        }

        if args.has("--json") {
            struct Entry: Encodable { let path: String; let findings: [CopyFinding] }
            try JSONOutput.print(results.map { Entry(path: $0.path, findings: $0.findings) })
        } else {
            for (index, result) in results.enumerated() {
                Terminal.out(args.has("--hide-names") ? "Item \(index + 1)" : result.path)
                if result.findings.isEmpty {
                    Terminal.out("  No copies found in snapshots, Time Machine or cloud folders.")
                }
                for finding in result.findings {
                    Terminal.out("  - \(finding.detail)")
                    Terminal.out("    Fix: \(finding.remedy)")
                }
            }
        }

        guard args.has("--purge-snapshots") else { return ExitCode.ok }

        // Purge only snapshots of the volumes holding the given items.
        var byVolume: [String: (VolumeInfo, Set<String>)] = [:]
        for result in results {
            if case .failure(let error) = safety.check(result.path) {
                Terminal.err("Skipping an item for snapshot purge: \(error.message(showPath: false))")
                continue
            }
            for finding in result.findings where finding.kind == .localSnapshot {
                var entry = byVolume[result.volume.mountPoint] ?? (result.volume, [])
                entry.1.formUnion(finding.identifiers.filter { !SnapshotPurger.isProtected($0) })
                byVolume[result.volume.mountPoint] = entry
            }
        }
        let total = byVolume.values.reduce(0) { $0 + $1.1.count }
        guard total > 0 else {
            Terminal.out("No snapshots to purge.")
            return ExitCode.ok
        }
        guard getuid() == 0 else {
            Terminal.err("Purging snapshots needs admin rights. Run again with sudo, or use the Shredder app.")
            return ExitCode.problems
        }
        if !args.has("--yes") {
            let prompt = "Delete \(total) APFS snapshot(s)? Time Machine backups on your backup disk are not affected. Type 'purge' to continue: "
            guard Terminal.ask(prompt) == "purge" else {
                Terminal.out("Cancelled. Nothing was changed.")
                return ExitCode.aborted
            }
        }
        var failures = 0
        for (volume, names) in byVolume.values {
            let outcome = try SnapshotPurger.purge(names.sorted(), volume: volume)
            Terminal.out("Deleted \(outcome.deleted.count) snapshot(s) on \(volume.volumeName ?? volume.mountPoint).")
            for (name, message) in outcome.failed {
                failures += 1
                Terminal.err("  Couldn't delete \(name): \(message)")
            }
        }
        return failures == 0 ? ExitCode.ok : ExitCode.problems
    }
}
