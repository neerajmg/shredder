import Darwin
import Foundation

/// Overwrites an item's name in its directory by renaming it to random names
/// before deletion. The first renames keep the original length, so on FAT and
/// exFAT every directory entry that held the old name is rewritten in place;
/// the last rename shortens it.
public enum NameScrubber {
    /// Renames the item at `path` `passes` times. Returns the final path.
    /// Never replaces an existing item (RENAME_EXCL).
    public static func scrub(_ path: String, passes: Int) throws -> String {
        guard passes > 0 else { return path }
        let directory = POSIX.parent(of: path)
        let originalLength = POSIX.lastComponent(of: path).utf8.count
        var current = path
        for pass in 0..<passes {
            let isLast = pass == passes - 1
            let length = isLast ? min(originalLength, 8) : originalLength
            current = try rename(current, in: directory, length: length)
            POSIX.syncDirectory(directory)
        }
        return current
    }

    private static func rename(_ from: String, in directory: String, length: Int) throws -> String {
        var lastError: Int32 = 0
        for _ in 0..<16 {
            let candidate = directory + "/" + SecureRandom.name(length: length)
            if renamex_np(from, candidate, UInt32(RENAME_EXCL)) == 0 {
                return candidate
            }
            lastError = errno
            if lastError == ENOTSUP || lastError == EINVAL {
                // Some file systems (exFAT and FAT through FSKit) don't support
                // exclusive rename. Check the name is free, then rename; with
                // random names a collision in between is practically impossible.
                if POSIX.exists(candidate) { continue }
                if Darwin.rename(from, candidate) == 0 { return candidate }
                lastError = errno
            }
            // Name taken (or collides case-insensitively): try another.
            if lastError != EEXIST { break }
        }
        throw ShredError.posix(operation: "rename", path: from, code: lastError)
    }
}
