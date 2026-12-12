import Darwin
import Foundation

public struct FreeSpaceWipeOptions: Sendable, Codable, Equatable {
    /// Times the free space is filled. One pass is enough on hard disks.
    public var passes: Int = 1
    /// APFS: entries created to force reuse of old metadata blocks (which
    /// hold file names). Nil picks a size from the volume capacity.
    public var churnEntries: Int?
    /// The user states that a drive of unknown type is a spinning hard disk.
    public var declaredRotational = false

    public init() {}
}

public struct FreeSpaceProgress: Sendable, Equatable {
    public enum Phase: String, Sendable {
        case journal, filling, churning, cleaningUp
    }

    public var phase: Phase
    public var done: Int64
    public var total: Int64

    public var fraction: Double { total > 0 ? min(1, Double(done) / Double(total)) : 0 }
}

public struct FreeSpaceWipeReport: Codable, Sendable, Equatable {
    public var mountPoint: String
    public var volumeSummary: String
    public var bytesWritten: Int64
    /// HFS+: the journal was moved so its old contents became free space.
    public var journalRelocated: Bool?
    public var churnedEntries: Int
    /// How sure it is that leftovers of earlier deletions are gone.
    public var assurance: Assurance
    public var notes: [String]
    public var cancelled: Bool
}

/// Overwrites a volume's free space, where leftovers of deleted files live.
///
/// - Fills free space with random data, then deletes the fill.
/// - HFS+: first turns the journal off and on, which moves it and frees the
///   old journal (which holds copies of file names) so the fill covers it.
/// - APFS: afterwards creates and deletes many entries with random names,
///   which forces APFS to reuse old metadata blocks holding file names.
///   Data fills never reach those blocks.
public final class FreeSpaceWiper: @unchecked Sendable {
    public static let markerPrefix = ".shredder-fill-"
    static let chunkSize = 8 << 20

    public init() {}

    /// Why this volume's free space can't be wiped, or nil if it can.
    public static func refusal(for volume: VolumeInfo) -> String? {
        if volume.isBootContainer {
            return "The startup disk's free space isn't wiped this way, and doesn't need it: on this Mac's internal SSD, deleted data is trimmed and hardware-encrypted. Filling it could also stop macOS from working"
        }
        if volume.isReadOnly { return "The volume is read-only" }
        if volume.isNetwork { return "Network shares can't be wiped from here; wipe free space on the server itself" }
        return nil
    }

    /// Assurance for leftovers of earlier deletions once free space is wiped.
    public static func assurance(after volume: VolumeInfo, declaredRotational: Bool,
                                 journalRelocated: Bool?) -> Assurance {
        var media = volume.isSDCard ? .solidState : volume.media
        if media == .unknown && declaredRotational { media = .rotational }

        if volume.isDiskImage {
            return Assurance(level: volume.isEncrypted ? .strong : .weak,
                             basis: "Disk image: free space inside it is overwritten, but the image file's own storage decides the rest",
                             toRaise: ["Delete the whole image file", StrategyPlanner.containerAdvice])
        }
        if volume.isEncrypted {
            return Assurance(level: .strong,
                             basis: "Encrypted volume with its free space overwritten",
                             residualRisks: ["Someone with the password and chip-level access could read leftovers in the drive's spare cells"],
                             toRaise: ["Erase the whole drive (crypto-erase) for Certain"])
        }
        if media == .rotational {
            var assurance = Assurance(level: .strong,
                                      basis: "Hard disk with its free space overwritten",
                                      residualRisks: ["Sectors the drive retired as bad keep old data"],
                                      toRaise: ["Physical destruction is the only 100% option for a hard disk"])
            if volume.fsType == "apfs" {
                assurance.note(risk: "On large APFS volumes, a few old metadata blocks holding file names may survive")
            }
            if volume.fsType == "hfs" && journalRelocated == false {
                assurance.cap(at: .weak, risk: "The journal couldn't be moved, so it may still hold file names",
                              toRaise: "Run wipe-free again with admin rights")
            }
            if volume.fsType == "msdos" || volume.fsType == "exfat" {
                assurance.note(risk: "Names of files deleted earlier without Shredder may remain in folder records")
            }
            return assurance
        }
        return Assurance(level: .weak,
                         basis: "Flash storage with its free space overwritten: the drive's controller still keeps old data in cells software can't reach",
                         toRaise: [StrategyPlanner.containerAdvice, StrategyPlanner.flashWholeDriveAdvice,
                                   StrategyPlanner.destroyAdvice])
    }

    /// Removes fill folders left by an interrupted run.
    @discardableResult
    public static func sweepLeftovers(mountPoint: String) -> Int {
        guard let names = try? POSIX.listDirectory(mountPoint) else { return 0 }
        var removed = 0
        for name in names where name.hasPrefix(markerPrefix) {
            if (try? FileManager.default.removeItem(atPath: mountPoint + "/" + name)) != nil { removed += 1 }
        }
        return removed
    }

    public func wipe(_ volume: VolumeInfo, options: FreeSpaceWipeOptions = FreeSpaceWipeOptions(),
                     progress: (@Sendable (FreeSpaceProgress) -> Void)? = nil,
                     isCancelled: (@Sendable () -> Bool)? = nil) throws -> FreeSpaceWipeReport {
        if let refusal = Self.refusal(for: volume) {
            throw ShredError.refused(path: volume.mountPoint, reason: refusal)
        }
        let mount = volume.mountPoint
        Self.sweepLeftovers(mountPoint: mount)
        var notes: [String] = []
        let cancelled = { isCancelled?() ?? false }

        var journalRelocated: Bool?
        if volume.fsType == "hfs" {
            progress?(FreeSpaceProgress(phase: .journal, done: 0, total: 1))
            journalRelocated = try Self.relocateJournal(mount, notes: &notes)
        }

        let fillDirectory = mount + "/" + Self.markerPrefix + SecureRandom.name(length: 8)
        guard mkdir(fillDirectory, 0o700) == 0 else {
            throw ShredError.posix(operation: "create fill folder", path: fillDirectory, code: errno)
        }
        defer {
            progress?(FreeSpaceProgress(phase: .cleaningUp, done: 0, total: 1))
            try? FileManager.default.removeItem(atPath: fillDirectory)
            POSIX.syncDirectory(mount)
        }

        var written: Int64 = 0
        var wasCancelled = false
        for _ in 0..<max(1, options.passes) {
            // APFS hands out blocks freed by recent deletions (the shred that
            // came just before) only after a few more transactions commit.
            Self.commitTransactions(in: fillDirectory)
            let free = Self.freeBytes(mount)
            let outcome = try fill(fillDirectory, volume: volume, expected: free, progress: progress, isCancelled: cancelled)
            written += outcome.written
            Self.removeContents(of: fillDirectory)
            POSIX.syncDirectory(fillDirectory)
            if outcome.cancelled {
                wasCancelled = true
                break
            }
        }

        var churned = 0
        if volume.fsType == "apfs" && !wasCancelled {
            Self.commitTransactions(in: fillDirectory)
            let target = options.churnEntries ?? Self.defaultChurn(capacity: Self.capacityBytes(mount))
            churned = try churn(fillDirectory, entries: target, progress: progress, isCancelled: cancelled)
            if churned < target && cancelled() { wasCancelled = true }
            Self.commitTransactions(in: fillDirectory)
        }
        if volume.isInternal == false && volume.fsType == "apfs" {
            notes.append("Other volumes on the same drive briefly ran out of space while it was filled")
        }

        var assurance = Self.assurance(after: volume, declaredRotational: options.declaredRotational,
                                       journalRelocated: journalRelocated)
        if wasCancelled {
            assurance.cap(at: .weak, risk: "Stopped before finishing", toRaise: "Run wipe-free again")
        }
        return FreeSpaceWipeReport(mountPoint: mount, volumeSummary: volume.summary, bytesWritten: written,
                                   journalRelocated: journalRelocated, churnedEntries: churned,
                                   assurance: assurance, notes: notes, cancelled: wasCancelled)
    }

    // MARK: - Steps

    /// Turns HFS+ journaling off and on. macOS then places a fresh journal
    /// elsewhere and frees the old one, so the fill overwrites old entries.
    static func relocateJournal(_ mount: String, notes: inout [String]) throws -> Bool {
        guard let info = try? Command.plist("/usr/sbin/diskutil", ["info", "-plist", mount]),
              info["JournalSize"] != nil else {
            return true // not journaled: nothing to move
        }
        let disable = try Command.run("/usr/sbin/diskutil", ["disableJournal", mount])
        guard disable.succeeded else {
            notes.append("Couldn't turn off the journal (\(disable.errorOutput.trimmingCharacters(in: .whitespacesAndNewlines))); old file names may remain in it")
            return false
        }
        let enable = try Command.run("/usr/sbin/diskutil", ["enableJournal", mount])
        guard enable.succeeded else {
            // The volume still works without a journal, but is less crash-safe.
            notes.append("IMPORTANT: journaling is now off on this volume. Turn it back on with: diskutil enableJournal \(mount)")
            return true
        }
        return true
    }

    private func fill(_ directory: String, volume: VolumeInfo, expected: Int64,
                      progress: (@Sendable (FreeSpaceProgress) -> Void)?,
                      isCancelled: () -> Bool) throws -> (written: Int64, cancelled: Bool) {
        // FAT can't hold files of 4 GB or more.
        let maxFileSize: Int64 = volume.fsType == "msdos" ? (4 << 30) - (1 << 20) : 16 << 30
        let blockSize = max(volume.blockSize, 512)
        var raw: UnsafeMutableRawPointer?
        guard posix_memalign(&raw, 16_384, Self.chunkSize) == 0, let buffer = raw else {
            throw ShredError.posix(operation: "allocate", path: directory, code: ENOMEM)
        }
        defer { free(buffer) }

        let stream = Keystream()
        var written: Int64 = 0
        var fileIndex = 0
        var chunk = Self.chunkSize
        while true {
            let path = directory + "/" + String(format: "%05d", fileIndex)
            fileIndex += 1
            let fd = open(path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
            if fd < 0 {
                if errno == ENOSPC { break }
                throw ShredError.posix(operation: "create fill file", path: path, code: errno)
            }
            _ = fcntl(fd, F_NOCACHE, 1)
            var offset: Int64 = 0
            var volumeFull = false
            while offset < maxFileSize {
                if isCancelled() {
                    close(fd)
                    return (written, true)
                }
                let length = Int(min(Int64(chunk), maxFileSize - offset))
                stream.fill(buffer, length)
                let n = pwrite(fd, buffer, length, offset)
                if n > 0 {
                    offset += Int64(n)
                    written += Int64(n)
                    progress?(FreeSpaceProgress(phase: .filling, done: written, total: max(expected, written)))
                    continue
                }
                if n < 0 && errno == EINTR { continue }
                if n < 0 && (errno == ENOSPC || errno == EDQUOT) {
                    // Squeeze the last bits in with smaller writes.
                    if chunk > blockSize {
                        chunk = max(blockSize, chunk / 4)
                        continue
                    }
                    volumeFull = true
                    break
                }
                if n < 0 && errno == EFBIG { break } // file size limit: start another file
                let code = n < 0 ? errno : EIO
                close(fd)
                throw ShredError.posix(operation: "fill free space", path: path, code: code)
            }
            POSIX.fullSync(fd)
            close(fd)
            if volumeFull || offset == 0 { break }
        }
        return (written, false)
    }

    /// Creates many entries with long random names, keeping them all until
    /// the end, then deletes them. Keeping them forces APFS to allocate many
    /// distinct metadata blocks, reusing old ones that hold file names;
    /// deleting each batch right away would recycle the same few blocks.
    private func churn(_ directory: String, entries: Int,
                       progress: (@Sendable (FreeSpaceProgress) -> Void)?, isCancelled: () -> Bool) throws -> Int {
        let batch = 2_000
        var created: [String] = []
        created.reserveCapacity(entries)
        defer {
            for path in created { unlink(path) }
            POSIX.syncDirectory(directory)
        }
        outer: while created.count < entries {
            if isCancelled() { break }
            for _ in 0..<min(batch, entries - created.count) {
                let path = directory + "/" + SecureRandom.name(length: 200)
                let fd = open(path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
                guard fd >= 0 else {
                    if errno == ENOSPC { break outer }
                    continue
                }
                close(fd)
                created.append(path)
            }
            POSIX.syncDirectory(directory)
            progress?(FreeSpaceProgress(phase: .churning, done: Int64(created.count), total: Int64(entries)))
        }
        return created.count
    }

    /// Commits a series of small flushed transactions.
    static func commitTransactions(in directory: String, count: Int = 24) {
        let path = directory + "/.commit"
        for _ in 0..<count {
            let fd = open(path, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0o600)
            if fd >= 0 {
                _ = write(fd, "x", 1)
                POSIX.fullSync(fd)
                close(fd)
            }
            unlink(path)
            POSIX.syncDirectory(directory)
        }
    }

    // MARK: - Helpers

    static func defaultChurn(capacity: Int64) -> Int {
        let gigabytes = Int(capacity / 1_000_000_000)
        return min(400_000, max(20_000, gigabytes * 2_000))
    }

    public static func freeBytes(_ mount: String) -> Int64 {
        var fs = statfs()
        guard statfs(mount, &fs) == 0 else { return 0 }
        return Int64(fs.f_bavail) * Int64(fs.f_bsize)
    }

    static func capacityBytes(_ mount: String) -> Int64 {
        var fs = statfs()
        guard statfs(mount, &fs) == 0 else { return 0 }
        return Int64(fs.f_blocks) * Int64(fs.f_bsize)
    }

    static func removeContents(of directory: String) {
        guard let names = try? POSIX.listDirectory(directory) else { return }
        for name in names { unlink(directory + "/" + name) }
    }
}
