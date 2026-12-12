import CryptoKit
import Foundation

extension ContainerStore {
    public struct MoveOutcome: Sendable, Equatable {
        /// Originals whose copies were checked byte for byte; safe to shred.
        public var verified: [String]
        public var problems: [String]
    }

    /// Copies items into an open container and checks every copy byte for
    /// byte (SHA-256). Originals are left in place: the caller shreds the
    /// verified ones.
    public func copyIn(_ paths: [String], to record: ContainerRecord, safety: SafetyGuard) throws -> MoveOutcome {
        let mount = try open(record)
        var outcome = MoveOutcome(verified: [], problems: [])
        for raw in paths {
            let path: String
            switch safety.check(raw) {
            case .success(let p): path = p
            case .failure(let error):
                outcome.problems.append(error.message(showPath: false))
                continue
            }
            let name = POSIX.lastComponent(of: path)
            if path == mount || path.hasPrefix(mount + "/") {
                outcome.problems.append("\(name) is already inside the container")
                continue
            }
            let destination = mount + "/" + name
            guard !POSIX.exists(destination) else {
                outcome.problems.append("\(name): an item with that name is already in the container")
                continue
            }
            do {
                try FileManager.default.copyItem(atPath: path, toPath: destination)
                if try Self.sameContents(path, destination) {
                    outcome.verified.append(path)
                } else {
                    outcome.problems.append("\(name): the copy doesn't match the original, so the original was kept")
                    try? FileManager.default.removeItem(atPath: destination)
                }
            } catch {
                outcome.problems.append("\(name): \(error.localizedDescription)")
                try? FileManager.default.removeItem(atPath: destination)
            }
        }
        return outcome
    }

    /// Byte-for-byte comparison (by SHA-256) of two files or folder trees.
    public static func sameContents(_ a: String, _ b: String) throws -> Bool {
        let left = try TreeWalker.postOrder(a).entries
        let right = try TreeWalker.postOrder(b).entries
        guard left.count == right.count else { return false }
        let rightByRelative = Dictionary(right.map { (String($0.path.dropFirst(b.count)), $0) },
                                         uniquingKeysWith: { first, _ in first })
        for entry in left {
            guard let other = rightByRelative[String(entry.path.dropFirst(a.count))], other.kind == entry.kind else {
                return false
            }
            if entry.kind == .file {
                guard entry.stat.size == other.stat.size, try digest(entry.path) == digest(other.path) else { return false }
            }
        }
        return true
    }

    static func digest(_ path: String) throws -> SHA256.Digest {
        let handle = try FileHandle(forReadingFrom: URL(fileURLWithPath: path))
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 4 << 20), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return hasher.finalize()
    }
}
