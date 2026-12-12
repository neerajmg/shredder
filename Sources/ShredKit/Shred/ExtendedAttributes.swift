import Darwin
import Foundation

/// Extended attributes and resource forks can hold copies of file data
/// (thumbnails, previews, old-style resource forks) and download origins.
public enum ExtendedAttributes {
    static let resourceFork = "com.apple.ResourceFork"

    public static func names(of path: String) -> [String] {
        let size = listxattr(path, nil, 0, XATTR_NOFOLLOW)
        guard size > 0 else { return [] }
        var buffer = [CChar](repeating: 0, count: size)
        let read = listxattr(path, &buffer, size, XATTR_NOFOLLOW)
        guard read > 0 else { return [] }
        return buffer[0..<read].split(separator: 0).map { String(decoding: $0.map { UInt8(bitPattern: $0) }, as: UTF8.self) }
    }

    /// Overwrites a resource fork in place, then empties it. Returns bytes written.
    public static func overwriteResourceFork(of path: String) -> Int64 {
        guard names(of: path).contains(resourceFork) else { return 0 }
        let forkPath = path + "/..namedfork/rsrc"
        let fd = open(forkPath, O_RDWR | O_CLOEXEC)
        guard fd >= 0 else { return 0 }
        defer { close(fd) }
        guard let st = try? POSIX.fstat(fd, path: forkPath), st.size > 0 else { return 0 }
        let result = try? OverwriteEngine.overwrite(fd: fd, path: forkPath, regions: [0..<st.size], passes: 1,
                                                    verify: false)
        _ = ftruncate(fd, 0)
        POSIX.fullSync(fd)
        return result?.bytesWritten ?? 0
    }

    /// Overwrites each attribute's value with random bytes of the same size,
    /// then removes it. Protected attributes that macOS refuses are skipped.
    public static func scrubAll(of path: String) {
        for name in names(of: path) {
            if name != resourceFork {
                let size = getxattr(path, name, nil, 0, 0, XATTR_NOFOLLOW)
                if size > 0 {
                    let noise = SecureRandom.bytes(size)
                    _ = setxattr(path, name, noise, size, 0, XATTR_NOFOLLOW)
                }
            }
            _ = removexattr(path, name, XATTR_NOFOLLOW)
        }
    }
}

/// Saved document versions (File > Revert To > Browse All Versions) are
/// kept by macOS in a hidden per-volume store, outside the file itself.
public enum DocumentVersions {
    /// Number of saved versions besides the current file.
    public static func count(of path: String) -> Int {
        NSFileVersion.otherVersionsOfItem(at: URL(fileURLWithPath: path))?.count ?? 0
    }

    /// Removes all saved versions. Returns false if versions remain.
    @discardableResult
    public static func removeOtherVersions(of path: String) -> Bool {
        let url = URL(fileURLWithPath: path)
        guard let versions = NSFileVersion.otherVersionsOfItem(at: url), !versions.isEmpty else { return true }
        do {
            try NSFileVersion.removeOtherVersionsOfItem(at: url)
        } catch {
            return false
        }
        return (NSFileVersion.otherVersionsOfItem(at: url)?.count ?? 0) == 0
    }
}
