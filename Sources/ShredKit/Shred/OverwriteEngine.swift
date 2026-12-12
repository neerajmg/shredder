import Darwin
import Foundation

public struct OverwriteResult: Sendable, Equatable {
    public var bytesWritten: Int64
    /// nil when no read-back check ran.
    public var verified: Bool?
}

/// Overwrites the data of an open file in place with random bytes.
public enum OverwriteEngine {
    static let chunkSize = 1 << 20
    static let alignment = 16_384

    /// Byte ranges to overwrite. Covers the slack after end-of-file up to the
    /// next block boundary, where old data can linger. For sparse files only
    /// the allocated regions are covered, so holes aren't filled in.
    public static func dataRegions(fd: Int32, size: Int64, blockSize: Int64, sparse: Bool) -> [Range<Int64>] {
        guard size > 0 else { return [] }
        let bs = max(blockSize, 512)
        func roundUp(_ value: Int64) -> Int64 { (value + bs - 1) / bs * bs }
        guard sparse else { return [0..<roundUp(size)] }

        var regions: [Range<Int64>] = []
        var offset: Int64 = 0
        while offset < size {
            let dataStart = lseek(fd, offset, SEEK_DATA)
            if dataStart < 0 {
                if errno == ENXIO { break } // no more data
                return [0..<roundUp(size)] // SEEK_DATA unsupported: cover everything
            }
            var holeStart = lseek(fd, dataStart, SEEK_HOLE)
            if holeStart < 0 { holeStart = size }
            let start = dataStart / bs * bs
            let end = min(roundUp(holeStart), roundUp(size))
            if start < end { regions.append(start..<end) }
            offset = max(holeStart, dataStart + 1)
        }
        return regions
    }

    /// Writes `passes` passes of random data over `regions`, flushing each
    /// pass to the medium, then optionally reads the last pass back.
    /// Throws `ShredError.aborted` if `isCancelled` turns true between chunks.
    public static func overwrite(fd: Int32, path: String, regions: [Range<Int64>], passes: Int, verify: Bool,
                                 progress: (Int64) -> Void = { _ in },
                                 isCancelled: () -> Bool = { false }) throws -> OverwriteResult {
        guard !regions.isEmpty, passes > 0 else {
            return OverwriteResult(bytesWritten: 0, verified: nil)
        }
        // Bypass the file cache so writes go to the disk and reads come from it.
        _ = fcntl(fd, F_NOCACHE, 1)

        var raw: UnsafeMutableRawPointer?
        guard posix_memalign(&raw, alignment, chunkSize) == 0, let buffer = raw else {
            throw ShredError.posix(operation: "allocate", path: path, code: ENOMEM)
        }
        defer { free(buffer) }

        var written: Int64 = 0
        var lastStream: Keystream?
        for _ in 0..<passes {
            let stream = Keystream()
            for region in regions {
                var offset = region.lowerBound
                while offset < region.upperBound {
                    if isCancelled() { throw ShredError.aborted("cancelled") }
                    let length = Int(min(Int64(chunkSize), region.upperBound - offset))
                    stream.fill(buffer, length)
                    try POSIX.pwriteAll(fd, buffer, length, offset, path: path)
                    offset += Int64(length)
                    written += Int64(length)
                    progress(Int64(length))
                }
            }
            POSIX.fullSync(fd)
            lastStream = stream
        }

        guard verify, let lastStream else {
            return OverwriteResult(bytesWritten: written, verified: nil)
        }

        var readRaw: UnsafeMutableRawPointer?
        guard posix_memalign(&readRaw, alignment, chunkSize) == 0, let readBuffer = readRaw else {
            throw ShredError.posix(operation: "allocate", path: path, code: ENOMEM)
        }
        defer { free(readBuffer) }

        let expected = lastStream.restarted()
        for region in regions {
            var offset = region.lowerBound
            while offset < region.upperBound {
                let length = Int(min(Int64(chunkSize), region.upperBound - offset))
                expected.fill(buffer, length)
                let got = try POSIX.preadAll(fd, readBuffer, length, offset, path: path)
                if got != length || memcmp(buffer, readBuffer, length) != 0 {
                    return OverwriteResult(bytesWritten: written, verified: false)
                }
                offset += Int64(length)
            }
        }
        return OverwriteResult(bytesWritten: written, verified: true)
    }
}
