import Darwin
import Foundation

public enum DriveVerifyMode: String, Codable, Sendable {
    case none, sample, full
}

public enum ReformatChoice: String, Codable, Sendable {
    /// Leave the drive blank (macOS will offer to initialize it).
    case none
    case apfs
    /// APFS with a password: every later deletion on it is protected.
    case apfsEncrypted
    case exfat
}

public struct DriveWipeOptions: Sendable {
    /// Nil: 1 pass for hard disks, 2 for flash.
    public var passes: Int?
    public var verify: DriveVerifyMode = .sample
    public var allowDiskImages = false
    public var reformat: ReformatChoice = .none
    public var volumeName = "Wiped"
    /// Password for `.apfsEncrypted`. Passed to diskutil on stdin only.
    public var passphrase: String?
    /// The user confirms every volume was encrypted from the drive's first use.
    public var encryptedSinceFirstUse = false
    public var declaredRotational = false

    public init() {}
}

public struct DriveWipeProgress: Sendable, Equatable {
    public enum Phase: Sendable, Equatable {
        case checking, cryptoErase, unmounting, writing(pass: Int, of: Int), verifying, trimming, reformatting
    }

    public var phase: Phase
    public var done: Int64
    public var total: Int64

    public var fraction: Double { total > 0 ? min(1, Double(done) / Double(total)) : 0 }
}

public struct DriveWipeReport: Codable, Sendable, Equatable {
    public var identity: DiskIdentity
    public var passes: Int
    public var bytesWritten: Int64
    public var verifyMode: DriveVerifyMode
    public var verified: Bool?
    public var cryptoErasedVolumes: [String]
    public var reformattedAs: ReformatChoice?
    public var assurance: Assurance
    public var notes: [String]
    public var cancelled: Bool
}

/// Wipes a whole external drive:
/// 1. re-checks it is the drive the user chose (identity) and allowed (safety rules),
/// 2. deletes encrypted APFS volumes first (crypto-erase: their keys are gone),
/// 3. resets the partition map so no file system is attached,
/// 4. blocks mounting, then overwrites every block of the raw device,
/// 5. reads samples (or everything) back to check,
/// 6. optionally reformats, encrypted APFS recommended.
public final class DriveWiper: @unchecked Sendable {
    static let chunkSize = 8 << 20
    let inspector: VolumeInspector
    let user: UserContext

    public init(inspector: VolumeInspector, user: UserContext = .current()) {
        self.inspector = inspector
        self.user = user
    }

    public static func defaultPasses(media: MediaKind) -> Int {
        media == .rotational ? 1 : 2
    }

    /// Assurance once the wipe finished and the check passed.
    public static func assurance(media: MediaKind, encryptedSinceFirstUse: Bool, allEncrypted: Bool,
                                 isDiskImage: Bool) -> Assurance {
        if isDiskImage {
            return Assurance(level: .weak, basis: "Disk image: every block of the image was overwritten, but the image file's own storage decides the rest",
                             toRaise: ["Delete the image file"])
        }
        if encryptedSinceFirstUse && allEncrypted {
            return Assurance(level: .certain,
                             basis: "Encrypted since first use, keys destroyed and every block overwritten: leftovers anywhere on the drive are ciphertext without a key",
                             residualRisks: ["Assumes the drive's password was strong and nobody else knows it"])
        }
        if media == .rotational {
            return Assurance(level: .strong,
                             basis: "Every block of the hard disk overwritten and checked",
                             residualRisks: ["Sectors the drive retired as bad keep old data"],
                             toRaise: ["Physical destruction (shredding, degaussing) is the only 100% option for a hard disk"])
        }
        return Assurance(level: .strong,
                         basis: "Every addressable block overwritten twice and checked (the NIST \"Clear\" level for flash)",
                         residualRisks: ["The drive's controller keeps spare cells that software can't reach; a lab removing the chips might read old data there"],
                         toRaise: [StrategyPlanner.destroyAdvice])
    }

    public func wipe(_ selected: DiskIdentity, options: DriveWipeOptions,
                     progress: (@Sendable (DriveWipeProgress) -> Void)? = nil,
                     isCancelled: (@Sendable () -> Bool)? = nil) throws -> DriveWipeReport {
        let cancelled = { isCancelled?() ?? false }
        progress?(DriveWipeProgress(phase: .checking, done: 0, total: 1))
        guard let drive = DriveEnumerator.describe(selected.bsdName, includeDiskImages: options.allowDiskImages,
                                                   inspector: inspector, user: user) else {
            throw ShredError.aborted("The drive is gone")
        }
        try confirmSameDrive(selected, options: options)
        if !drive.identity.isDiskImage && getuid() != 0 {
            throw ShredError.refused(path: "/dev/" + selected.bsdName,
                                     reason: "Writing to a whole drive needs admin rights (run with sudo, or use the app)")
        }

        var notes: [String] = []
        let media: MediaKind = drive.media == .unknown && options.declaredRotational ? .rotational : drive.media
        let passes = max(1, options.passes ?? Self.defaultPasses(media: media))
        let allEncrypted = drive.allVolumesEncrypted

        // Crypto-erase: delete encrypted APFS volumes, destroying their keys.
        var cryptoErased: [String] = []
        for volume in drive.volumes where volume.isEncrypted && volume.isAPFS {
            progress?(DriveWipeProgress(phase: .cryptoErase, done: Int64(cryptoErased.count),
                                        total: Int64(drive.volumes.count)))
            try confirmSameDrive(selected, options: options)
            let result = try Command.run("/usr/sbin/diskutil", ["apfs", "deleteVolume", volume.identifier])
            if result.succeeded {
                cryptoErased.append(volume.name ?? volume.identifier)
            } else {
                notes.append("Couldn't delete encrypted volume \(volume.name ?? volume.identifier) first; the overwrite covers it")
            }
        }

        // Detach every file system: unmount, then replace the partition map
        // with empty space, which also removes APFS containers.
        progress?(DriveWipeProgress(phase: .unmounting, done: 0, total: 1))
        try confirmSameDrive(selected, options: options)
        let unmount = try Command.run("/usr/sbin/diskutil", ["unmountDisk", selected.bsdName])
        guard unmount.succeeded else {
            throw ShredError.command(name: "diskutil unmountDisk", status: unmount.status,
                                     message: "A volume on this drive is in use. Quit apps using it and try again. \(unmount.errorOutput)")
        }
        try confirmSameDrive(selected, options: options)
        try Command.check("/usr/sbin/diskutil", ["partitionDisk", selected.bsdName, "1", "GPT", "free", "%noformat%", "R"])

        // Raw overwrite with mounts blocked.
        let blocker = MountBlocker(bsdName: selected.bsdName)
        defer { blocker?.release() }
        try confirmSameDrive(selected, options: options)
        let raw = try RawDevice(bsdName: selected.bsdName)
        defer { raw.close() }
        guard raw.size == selected.mediaSize else {
            throw ShredError.aborted("The drive reports a different size than when it was chosen")
        }

        var written: Int64 = 0
        var lastStream: Keystream?
        var wasCancelled = false
        passLoop: for pass in 1...passes {
            let stream = Keystream()
            var offset: Int64 = 0
            while offset < raw.size {
                if cancelled() {
                    wasCancelled = true
                    break passLoop
                }
                let length = Int(min(Int64(Self.chunkSize), raw.size - offset))
                try raw.write(stream, offset: offset, length: length)
                offset += Int64(length)
                written += Int64(length)
                progress?(DriveWipeProgress(phase: .writing(pass: pass, of: passes), done: offset, total: raw.size))
            }
            raw.synchronize()
            lastStream = stream
        }

        var verified: Bool?
        if !wasCancelled, options.verify != .none, let lastStream {
            verified = try verify(raw, stream: lastStream, mode: options.verify, progress: progress,
                                  isCancelled: cancelled)
            if verified == nil { wasCancelled = true }
        }
        if !wasCancelled && media != .rotational {
            // Tell flash the whole drive is free, so its controller can erase
            // old cells. Many USB adapters don't pass this on; that's fine.
            progress?(DriveWipeProgress(phase: .trimming, done: 0, total: 1))
            if !raw.unmapAll() { notes.append("The drive (or its adapter) doesn't support TRIM; skipped") }
        }
        raw.close()
        blocker?.release()

        var reformatted: ReformatChoice?
        if !wasCancelled && options.reformat != .none {
            progress?(DriveWipeProgress(phase: .reformatting, done: 0, total: 1))
            try confirmSameDrive(selected, options: options)
            try reformat(selected.bsdName, as: options.reformat, name: options.volumeName, passphrase: options.passphrase)
            reformatted = options.reformat
        }

        var assurance = Self.assurance(media: media, encryptedSinceFirstUse: options.encryptedSinceFirstUse,
                                       allEncrypted: allEncrypted, isDiskImage: drive.identity.isDiskImage)
        if wasCancelled {
            assurance.cap(at: .weak, risk: "Stopped before every block was overwritten", toRaise: "Run the wipe again")
        } else if verified == false {
            assurance.cap(at: .weak, risk: "The read-back check found blocks that don't hold what was written",
                          toRaise: "The drive may be failing; physical destruction is the safe choice")
        } else if verified == nil {
            assurance.note(risk: "Not checked by reading back")
        }
        return DriveWipeReport(identity: selected, passes: passes, bytesWritten: written, verifyMode: options.verify,
                               verified: verified, cryptoErasedVolumes: cryptoErased, reformattedAs: reformatted,
                               assurance: assurance, notes: notes, cancelled: wasCancelled)
    }

    /// Formats a wiped drive, after checking it is still the drive that was
    /// chosen. Runs as the user (no admin rights needed for external drives);
    /// a password goes to diskutil on stdin only.
    public func reformat(_ selected: DiskIdentity, as choice: ReformatChoice, name: String, passphrase: String?,
                         allowDiskImages: Bool) throws {
        var options = DriveWipeOptions()
        options.allowDiskImages = allowDiskImages
        try confirmSameDrive(selected, options: options)
        try reformat(selected.bsdName, as: choice, name: name, passphrase: passphrase)
    }

    /// Throws unless `selected` still names the same, allowed drive.
    func confirmSameDrive(_ selected: DiskIdentity, options: DriveWipeOptions) throws {
        guard let now = DiskIdentity.capture(selected.bsdName) else {
            throw ShredError.aborted("The drive is gone")
        }
        guard now.isSameDrive(as: selected) else {
            throw ShredError.aborted("\(selected.bsdName) is no longer the drive you chose (was it unplugged or replaced?). Nothing more was written")
        }
        if let refusal = DriveSafety.refusal(identity: now, allowDiskImages: options.allowDiskImages,
                                             inspector: inspector, user: user) {
            throw ShredError.refused(path: "/dev/" + selected.bsdName, reason: refusal)
        }
    }

    /// Reads back the last pass. Returns nil if cancelled.
    private func verify(_ raw: RawDevice, stream: Keystream, mode: DriveVerifyMode,
                        progress: (@Sendable (DriveWipeProgress) -> Void)?, isCancelled: () -> Bool) throws -> Bool? {
        let chunk = Int64(Self.chunkSize)
        var offsets: [Int64]
        if mode == .full {
            offsets = Array(stride(from: Int64(0), to: raw.size, by: Int(chunk)))
        } else {
            // First and last 64 MB, plus 256 chunks spread across the drive.
            let count = (raw.size + chunk - 1) / chunk
            var set = Set<Int64>()
            for i in 0..<min(count, 8) { set.insert(i * chunk) }
            for i in max(0, count - 8)..<count { set.insert(i * chunk) }
            for _ in 0..<min(Int(count), 256) { set.insert(Int64.random(in: 0..<count) * chunk) }
            offsets = set.sorted()
        }
        for (index, offset) in offsets.enumerated() {
            if isCancelled() { return nil }
            let length = Int(min(chunk, raw.size - offset))
            guard try raw.matches(stream.seeked(to: offset), offset: offset, length: length) else { return false }
            progress?(DriveWipeProgress(phase: .verifying, done: Int64(index + 1), total: Int64(offsets.count)))
        }
        return true
    }

    private func reformat(_ bsdName: String, as choice: ReformatChoice, name: String, passphrase: String?) throws {
        switch choice {
        case .none:
            return
        case .exfat:
            try Command.check("/usr/sbin/diskutil", ["eraseDisk", "ExFAT", name, "GPT", bsdName])
        case .apfs:
            try Command.check("/usr/sbin/diskutil", ["eraseDisk", "APFS", name, "GPT", bsdName])
        case .apfsEncrypted:
            guard let passphrase, !passphrase.isEmpty else {
                throw ShredError.invalidArgument("An encrypted volume needs a password")
            }
            try Command.check("/usr/sbin/diskutil", ["eraseDisk", "APFS", name, "GPT", bsdName])
            let volumes = DriveEnumerator.volumes(on: bsdName).filter(\.isAPFS)
            guard let volume = volumes.first else {
                throw ShredError.aborted("Formatted, but couldn't find the new volume to encrypt")
            }
            // The password goes in on stdin, never on the command line.
            try Command.check("/usr/sbin/diskutil", ["apfs", "encryptVolume", volume.identifier, "-user", "disk",
                                                     "-stdinpassphrase"],
                              stdin: Data((passphrase + "\n").utf8))
        }
    }
}

/// A raw whole-disk device opened for writing.
final class RawDevice {
    private var fd: Int32
    let path: String
    let size: Int64
    let blockSize: Int
    private let buffer: UnsafeMutableRawPointer
    private let readBuffer: UnsafeMutableRawPointer

    // From <sys/disk.h>; Swift doesn't import these function-like macros.
    static let getBlockSize: UInt = 0x4004_6418     // DKIOCGETBLOCKSIZE
    static let getBlockCount: UInt = 0x4008_6419    // DKIOCGETBLOCKCOUNT
    static let synchronize: UInt = 0x8018_6416      // DKIOCSYNCHRONIZE
    static let unmap: UInt = 0x8010_641F            // DKIOCUNMAP

    init(bsdName: String) throws {
        path = "/dev/r" + bsdName
        fd = open(path, O_RDWR | O_CLOEXEC)
        guard fd >= 0 else { throw ShredError.posix(operation: "open drive", path: path, code: errno) }
        var blockSize: UInt32 = 0
        var blockCount: UInt64 = 0
        guard ioctl(fd, Self.getBlockSize, &blockSize) == 0, ioctl(fd, Self.getBlockCount, &blockCount) == 0,
              blockSize > 0 else {
            let code = errno
            Darwin.close(fd)
            throw ShredError.posix(operation: "read drive size", path: path, code: code)
        }
        self.blockSize = Int(blockSize)
        size = Int64(blockCount) * Int64(blockSize)
        var a: UnsafeMutableRawPointer?
        var b: UnsafeMutableRawPointer?
        guard posix_memalign(&a, 16_384, DriveWiper.chunkSize) == 0, let a,
              posix_memalign(&b, 16_384, DriveWiper.chunkSize) == 0, let b else {
            Darwin.close(fd)
            throw ShredError.posix(operation: "allocate", path: path, code: ENOMEM)
        }
        buffer = a
        readBuffer = b
    }

    func write(_ stream: Keystream, offset: Int64, length: Int) throws {
        stream.fill(buffer, length)
        try POSIX.pwriteAll(fd, buffer, length, offset, path: path)
    }

    func matches(_ stream: Keystream, offset: Int64, length: Int) throws -> Bool {
        stream.fill(buffer, length)
        let got = try POSIX.preadAll(fd, readBuffer, length, offset, path: path)
        return got == length && memcmp(buffer, readBuffer, length) == 0
    }

    func synchronize() {
        var request = [UInt8](repeating: 0, count: 24) // dk_synchronize_t: whole device
        if request.withUnsafeMutableBytes({ ioctl(fd, Self.synchronize, $0.baseAddress!) }) != 0 {
            _ = fsync(fd)
        }
    }

    /// TRIM the whole device. Returns false if unsupported.
    func unmapAll() -> Bool {
        var extent: (UInt64, UInt64) = (0, UInt64(size))
        return withUnsafeMutablePointer(to: &extent) { extentPointer -> Bool in
            // dk_unmap_t: { dk_extent_t *extents; uint32_t extentsCount; uint32_t options; }
            var request = [UInt8](repeating: 0, count: 16)
            request.withUnsafeMutableBytes { raw in
                raw.storeBytes(of: UInt(bitPattern: extentPointer), toByteOffset: 0, as: UInt.self)
                raw.storeBytes(of: UInt32(1), toByteOffset: 8, as: UInt32.self)
            }
            return request.withUnsafeMutableBytes { ioctl(fd, Self.unmap, $0.baseAddress!) } == 0
        }
    }

    func close() {
        if fd >= 0 {
            Darwin.close(fd)
            fd = -1
        }
    }

    deinit {
        close()
        free(buffer)
        free(readBuffer)
    }
}
