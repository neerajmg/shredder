import Darwin
import Foundation

/// Deletes APFS snapshots that may hold copies of shredded data. Needs root.
public enum SnapshotPurger {
    public struct Outcome: Sendable, Equatable {
        public var deleted: [String]
        public var failed: [String: String]
    }

    /// Snapshots the tool will never delete: the sealed system snapshot
    /// macOS boots from.
    public static func isProtected(_ name: String) -> Bool {
        name.hasPrefix("com.apple.os.update-") || name.hasPrefix("com.apple.bless")
    }

    public static func purge(_ names: [String], volume: VolumeInfo) throws -> Outcome {
        guard getuid() == 0 else {
            throw ShredError.refused(path: volume.mountPoint, reason: "Deleting snapshots needs admin rights (run with sudo, or use the app)")
        }
        guard volume.fsType == "apfs" else { return Outcome(deleted: [], failed: [:]) }
        var outcome = Outcome(deleted: [], failed: [:])
        for name in names where !isProtected(name) {
            let result: CommandResult?
            if name.hasPrefix("com.apple.TimeMachine."), let date = timeMachineDateToken(name) {
                result = try? Command.run("/usr/bin/tmutil", ["deletelocalsnapshots", date])
            } else {
                result = try? Command.run("/usr/sbin/diskutil",
                                          ["apfs", "deleteSnapshot", volume.mountPoint, "-name", name])
            }
            if let result, result.succeeded {
                outcome.deleted.append(name)
            } else {
                let message = result.map { $0.errorOutput.isEmpty ? $0.output : $0.errorOutput } ?? "couldn't run"
                outcome.failed[name] = message.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        return outcome
    }

    /// "com.apple.TimeMachine.2026-12-11-120000.local" -> "2026-12-11-120000".
    static func timeMachineDateToken(_ name: String) -> String? {
        guard let range = name.range(of: #"\d{4}-\d{2}-\d{2}-\d{6}"#, options: .regularExpression) else { return nil }
        return String(name[range])
    }
}
