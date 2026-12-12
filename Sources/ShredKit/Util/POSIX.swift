import Darwin
import Foundation

/// The subset of `struct stat` that ShredKit needs, as a Sendable value.
public struct FileStat: Sendable, Equatable {
    public let mode: UInt16
    public let nlink: UInt16
    public let inode: UInt64
    public let device: Int32
    public let size: Int64
    public let blocks: Int64
    public let blockSize: Int32
    public let flags: UInt32
    public let birthDate: Date

    init(_ s: stat) {
        mode = s.st_mode
        nlink = s.st_nlink
        inode = s.st_ino
        device = s.st_dev
        size = s.st_size
        blocks = s.st_blocks
        blockSize = s.st_blksize
        flags = s.st_flags
        birthDate = Date(timeIntervalSince1970: TimeInterval(s.st_birthtimespec.tv_sec)
            + TimeInterval(s.st_birthtimespec.tv_nsec) / 1_000_000_000)
    }

    public var fileType: UInt16 { mode & S_IFMT }
    public var isRegular: Bool { fileType == S_IFREG }
    public var isDirectory: Bool { fileType == S_IFDIR }
    public var isSymlink: Bool { fileType == S_IFLNK }

    /// Same file system object (device + inode).
    public func sameObject(as other: FileStat) -> Bool {
        device == other.device && inode == other.inode
    }
}

public enum POSIX {
    /// `lstat`: never follows a symlink.
    public static func lstat(_ path: String) throws -> FileStat {
        var s = stat()
        guard Darwin.lstat(path, &s) == 0 else {
            throw ShredError.posix(operation: "lstat", path: path, code: errno)
        }
        return FileStat(s)
    }

    public static func fstat(_ fd: Int32, path: String) throws -> FileStat {
        var s = stat()
        guard Darwin.fstat(fd, &s) == 0 else {
            throw ShredError.posix(operation: "fstat", path: path, code: errno)
        }
        return FileStat(s)
    }

    public static func exists(_ path: String) -> Bool {
        var s = stat()
        return Darwin.lstat(path, &s) == 0
    }

    /// Flush file data all the way to the storage medium. Plain `fsync` on
    /// macOS only hands data to the drive, which may keep it in its cache.
    /// Some file systems reject F_FULLFSYNC; fall back to fsync there.
    public static func fullSync(_ fd: Int32) {
        if fcntl(fd, F_FULLFSYNC) != 0 {
            _ = fsync(fd)
        }
    }

    /// Flush a directory's metadata (after renames or unlinks inside it).
    public static func syncDirectory(_ directory: String) {
        let fd = open(directory, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard fd >= 0 else { return }
        fullSync(fd)
        close(fd)
    }

    /// Writes all of `count` bytes at `offset`, retrying short writes and EINTR.
    public static func pwriteAll(_ fd: Int32, _ buffer: UnsafeRawPointer, _ count: Int, _ offset: Int64,
                                 path: String) throws {
        var done = 0
        while done < count {
            let n = Darwin.pwrite(fd, buffer + done, count - done, offset + Int64(done))
            if n < 0 {
                if errno == EINTR { continue }
                throw ShredError.posix(operation: "write", path: path, code: errno)
            }
            if n == 0 {
                throw ShredError.posix(operation: "write", path: path, code: EIO)
            }
            done += n
        }
    }

    /// Reads exactly `count` bytes at `offset` (fewer only at end of file).
    @discardableResult
    public static func preadAll(_ fd: Int32, _ buffer: UnsafeMutableRawPointer, _ count: Int, _ offset: Int64,
                                path: String) throws -> Int {
        var done = 0
        while done < count {
            let n = Darwin.pread(fd, buffer + done, count - done, offset + Int64(done))
            if n < 0 {
                if errno == EINTR { continue }
                throw ShredError.posix(operation: "read", path: path, code: errno)
            }
            if n == 0 { break }
            done += n
        }
        return done
    }

    /// Lexically normalizes an absolute path: collapses "//", "." and "..".
    public static func normalize(_ path: String) -> String {
        var parts: [Substring] = []
        for component in path.split(separator: "/", omittingEmptySubsequences: true) {
            if component == "." { continue }
            if component == ".." {
                if !parts.isEmpty { parts.removeLast() }
                continue
            }
            parts.append(component)
        }
        return "/" + parts.joined(separator: "/")
    }

    /// Resolves symlinks in every component except the last one, so that the
    /// returned path names the item itself (a symlink stays a symlink).
    public static func resolveParent(_ absolutePath: String) -> String {
        let normalized = normalize(absolutePath)
        if normalized == "/" { return "/" }
        let parent = (normalized as NSString).deletingLastPathComponent
        let name = (normalized as NSString).lastPathComponent
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX) + 1)
        guard realpath(parent, &buffer) != nil else { return normalized }
        let resolvedParent = String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        return resolvedParent == "/" ? "/" + name : resolvedParent + "/" + name
    }

    /// Every entry in a folder (except "." and ".."), straight from readdir.
    /// Foundation's listing hides AppleDouble "._" files, which can hold
    /// copies of file details, so it must not be used for shredding.
    public static func listDirectory(_ path: String) throws -> [String] {
        guard let dir = opendir(path) else {
            throw ShredError.posix(operation: "list folder", path: path, code: errno)
        }
        defer { closedir(dir) }
        var names: [String] = []
        while let entry = readdir(dir) {
            let name = withUnsafeBytes(of: entry.pointee.d_name) { raw -> String in
                let length = min(Int(entry.pointee.d_namlen), raw.count)
                return String(decoding: raw.prefix(length), as: UTF8.self)
            }
            if name != "." && name != ".." { names.append(name) }
        }
        return names
    }

    public static func parent(of path: String) -> String {
        (path as NSString).deletingLastPathComponent
    }

    public static func lastComponent(of path: String) -> String {
        (path as NSString).lastPathComponent
    }
}

extension String {
    /// Reads a fixed-size C char array (as imported into Swift as a tuple).
    init<T>(fixedCString tuple: T) {
        self = withUnsafeBytes(of: tuple) { raw in
            let length = raw.firstIndex(of: 0) ?? raw.count
            return String(decoding: raw.prefix(length), as: UTF8.self)
        }
    }
}
