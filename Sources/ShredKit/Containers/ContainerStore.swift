import Darwin
import Foundation

public struct ContainerRecord: Codable, Sendable, Equatable {
    public var id: String
    public var name: String
    public var imagePath: String
    public var createdAt: Date
}

public struct ContainerStatus: Sendable, Equatable {
    public var record: ContainerRecord
    public var imageExists: Bool
    public var keyPresent: Bool
    public var mountPoint: String?
    /// The image's whole disk while attached, e.g. "disk6".
    public var device: String?

    public var isOpen: Bool { mountPoint != nil }
}

public struct ContainerDestroyReport: Sendable, Equatable {
    public var name: String
    public var keyDestroyed: Bool
    public var snapshotsPurged: [String]
    public var snapshotsRemaining: [String]
    public var imageRemoved: Bool
    public var assurance: Assurance
    public var notes: [String]
}

/// Encrypted containers whose key exists only on this Mac.
///
/// A container is an encrypted disk image (AES-256). Its key is 32 random
/// bytes stored in a file in ~/Library/Application Support/Shredder/keys,
/// a folder excluded from Time Machine and Spotlight before any key is
/// written. No password is involved, so there is nothing to guess or coerce.
/// Destroying a container deletes the key: whatever the image left behind on
/// any drive (flash spare cells included) is ciphertext without a key.
///
/// The price: if this Mac is lost or erased, its containers can't be opened.
public final class ContainerStore: @unchecked Sendable {
    public let user: UserContext
    let hardware: HardwareInfo
    let inspector: VolumeInspector

    public init(user: UserContext = .current(), hardware: HardwareInfo = .current(),
                inspector: VolumeInspector = VolumeInspector()) {
        self.user = user
        self.hardware = hardware
        self.inspector = inspector
    }

    public var directory: String { user.appSupportDirectory }
    var keysDirectory: String { directory + "/keys" }
    var registryPath: String { directory + "/containers.json" }

    func keyPath(_ id: String) -> String { keysDirectory + "/" + id + ".key" }

    // MARK: - Registry

    public func records() -> [ContainerRecord] {
        guard let data = FileManager.default.contents(atPath: registryPath) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode([ContainerRecord].self, from: data)) ?? []
    }

    func save(_ records: [ContainerRecord]) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(records).write(to: URL(fileURLWithPath: registryPath), options: .atomic)
        giveToUser(registryPath)
    }

    public func find(_ nameOrID: String) -> ContainerRecord? {
        let all = records()
        return all.first { $0.id == nameOrID } ?? all.first { $0.name == nameOrID }
    }

    public func status(of record: ContainerRecord) -> ContainerStatus {
        let attached = Self.attachedImages()[POSIX.normalize(record.imagePath)]
        return ContainerStatus(record: record, imageExists: POSIX.exists(record.imagePath),
                               keyPresent: POSIX.exists(keyPath(record.id)),
                               mountPoint: attached?.mountPoint, device: attached?.device)
    }

    public func list() -> [ContainerStatus] { records().map(status(of:)) }

    /// The container mounted at `mountPoint`, if it is one of ours.
    public func record(forMountPoint mountPoint: String) -> ContainerRecord? {
        let attached = Self.attachedImages()
        return records().first { attached[POSIX.normalize($0.imagePath)]?.mountPoint == mountPoint }
    }

    // MARK: - Key folder

    /// Creates the support folders (owner-only), excluded from Time Machine
    /// and Spotlight before any key is written. Returns false if the Time
    /// Machine exclusion couldn't be set.
    @discardableResult
    func prepareDirectories() throws -> Bool {
        for path in [directory, keysDirectory] where !POSIX.exists(path) {
            guard mkdir(path, 0o700) == 0 || errno == EEXIST else {
                throw ShredError.posix(operation: "create folder", path: path, code: errno)
            }
            giveToUser(path)
        }
        _ = chmod(keysDirectory, 0o700)
        let neverIndex = directory + "/.metadata_never_index"
        if !POSIX.exists(neverIndex) {
            FileManager.default.createFile(atPath: neverIndex, contents: Data())
            giveToUser(neverIndex)
        }
        _ = try? Command.run("/usr/bin/tmutil", ["addexclusion", directory])
        return isExcludedFromBackups()
    }

    public func isExcludedFromBackups() -> Bool {
        guard let result = try? Command.run("/usr/bin/tmutil", ["isexcluded", directory]) else { return false }
        return result.output.contains("[Excluded]")
    }

    /// Files created while running as root (sudo) would otherwise belong to root.
    private func giveToUser(_ path: String) {
        guard getuid() == 0, let pw = getpwnam(user.userName) else { return }
        _ = lchown(path, pw.pointee.pw_uid, pw.pointee.pw_gid)
    }

    private func readKey(_ id: String) throws -> Data {
        let path = keyPath(id)
        guard let data = FileManager.default.contents(atPath: path), data.count == 32 else {
            throw ShredError.refused(path: path, reason: "This container's key is missing: it was destroyed, or the container was made on another Mac")
        }
        return data
    }

    /// The key as the passphrase disk images expect (hex text).
    private func passphrase(_ key: Data) -> Data {
        Data(key.map { String(format: "%02x", $0) }.joined().utf8)
    }

    // MARK: - Lifecycle

    public func create(name: String, in folder: String, size: Int64) throws -> ContainerRecord {
        guard !name.isEmpty, !name.contains("/"), !name.hasPrefix("."), name.count <= 60 else {
            throw ShredError.invalidArgument("Container names can't be empty, start with a dot, contain '/', or exceed 60 characters")
        }
        guard find(name) == nil else { throw ShredError.invalidArgument("A container named \(name) already exists") }
        guard size >= 32 << 20 else { throw ShredError.invalidArgument("A container needs at least 32 MB") }
        let folderPath = POSIX.resolveParent(folder.hasPrefix("/") ? folder : FileManager.default.currentDirectoryPath + "/" + folder)
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: folderPath, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw ShredError.invalidArgument("No such folder: \(folder)")
        }
        let imagePath = folderPath + "/" + name + ".sparsebundle"
        guard !POSIX.exists(imagePath) else { throw ShredError.invalidArgument("\(imagePath) already exists") }

        try prepareDirectories()
        let id = UUID().uuidString
        let key = Data(SecureRandom.bytes(32))
        let keyFile = keyPath(id)
        let fd = Darwin.open(keyFile, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw ShredError.posix(operation: "write key", path: keyFile, code: errno) }
        let wrote = key.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, 32) }
        POSIX.fullSync(fd)
        Darwin.close(fd)
        giveToUser(keyFile)
        guard wrote == 32 else { throw ShredError.posix(operation: "write key", path: keyFile, code: EIO) }

        do {
            try DiskImageTool.createEncrypted(at: imagePath, volumeName: name, size: size, passphrase: passphrase(key))
        } catch {
            unlink(keyFile)
            throw error
        }
        let record = ContainerRecord(id: id, name: name, imagePath: imagePath,
                                     createdAt: Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down)))
        try save(records() + [record])
        return record
    }

    /// Attaches and mounts a container. Returns its mount point.
    public func open(_ record: ContainerRecord) throws -> String {
        let current = status(of: record)
        if let mount = current.mountPoint { return mount }
        guard current.imageExists else {
            throw ShredError.refused(path: record.imagePath, reason: "The container image isn't there (is its drive connected?)")
        }
        let key = try readKey(record.id)
        return try DiskImageTool.attachEncrypted(record.imagePath, passphrase: passphrase(key))
    }

    public func close(_ record: ContainerRecord, force: Bool = false) throws {
        guard let device = status(of: record).device else { return }
        try DiskImageTool.detach(device, force: force)
    }

    /// Destroys a container: closes it, deletes its key, purges local
    /// snapshots that may hold the key (needs admin rights), then deletes
    /// the image itself.
    public func destroy(_ record: ContainerRecord, purgeSnapshots: Bool,
                        removeImage: (String) -> Bool) throws -> ContainerDestroyReport {
        var notes: [String] = []
        if status(of: record).isOpen {
            try close(record)
        }
        let keyFile = keyPath(record.id)
        let keyBirth = (try? POSIX.lstat(keyFile))?.birthDate ?? record.createdAt
        let keyVolume = try inspector.volume(forPath: keysDirectory)

        var keyDestroyed = false
        if POSIX.exists(keyFile) {
            // Overwrite first: it matters if the home folder is on a hard disk.
            let fd = Darwin.open(keyFile, O_RDWR | O_NOFOLLOW | O_CLOEXEC)
            if fd >= 0 {
                _ = try? OverwriteEngine.overwrite(fd: fd, path: keyFile, regions: [0..<4096], passes: 1, verify: false)
                _ = ftruncate(fd, 0)
                POSIX.fullSync(fd)
                Darwin.close(fd)
            }
            keyDestroyed = unlink(keyFile) == 0
            POSIX.syncDirectory(keysDirectory)
        } else {
            keyDestroyed = true
            notes.append("The key was already gone")
        }
        guard keyDestroyed else {
            throw ShredError.posix(operation: "delete key", path: keyFile, code: errno)
        }
        try save(records().filter { $0.id != record.id })

        // Local snapshots of the home volume taken since the key existed hold a copy of it.
        let finder = CopyFinder(inspector: inspector, homeDirectory: user.homeDirectory)
        var remaining = finder.snapshots(of: keyVolume)
            .filter { snapshot in snapshot.date.map { $0 >= keyBirth.addingTimeInterval(-60) } ?? true }
            .map(\.name)
            .filter { !SnapshotPurger.isProtected($0) }
        var purged: [String] = []
        if purgeSnapshots && !remaining.isEmpty && getuid() == 0 {
            let outcome = try SnapshotPurger.purge(remaining, volume: keyVolume)
            purged = outcome.deleted
            remaining = Array(outcome.failed.keys)
        }

        let imageRemoved = POSIX.exists(record.imagePath) ? removeImage(record.imagePath) : true
        if !imageRemoved { notes.append("The image file couldn't be removed; without its key it is unreadable anyway") }

        var assurance: Assurance
        if hardware.hasHardwareStorageEncryption && keyVolume.isFileVault && keyVolume.isInternal {
            assurance = Assurance(level: .certain,
                                  basis: "The key existed only on this Mac and is destroyed; everything the container left on any drive is ciphertext without a key")
        } else {
            assurance = Assurance(level: .strong,
                                  basis: "The key is deleted, but this Mac's storage doesn't guarantee its leftovers are unreadable",
                                  residualRisks: ["Someone with your Mac and its password might recover the deleted key"],
                                  toRaise: keyVolume.isFileVault ? [] : ["Turn on FileVault"])
        }
        if !remaining.isEmpty {
            assurance.cap(at: .weak, risk: "\(remaining.count) local snapshot(s) taken while the container existed still hold its key",
                          toRaise: "Purge them with admin rights: sudo shredder copies --purge-snapshots ~/Library/Application\\ Support/Shredder")
        }
        if !isExcludedFromBackups() {
            assurance.cap(at: .weak, risk: "The key folder isn't excluded from Time Machine, so backups may hold the key",
                          toRaise: "Delete Time Machine backups made since the container was created")
        }
        return ContainerDestroyReport(name: record.name, keyDestroyed: keyDestroyed, snapshotsPurged: purged,
                                      snapshotsRemaining: remaining, imageRemoved: imageRemoved,
                                      assurance: assurance, notes: notes)
    }

    // MARK: - Attached images

    struct Attached {
        let device: String
        let mountPoint: String?
    }

    /// Attached disk images by image path.
    static func attachedImages() -> [String: Attached] {
        guard let d = try? Command.plist("/usr/bin/hdiutil", ["info", "-plist"]),
              let images = d["images"] as? [[String: Any]] else { return [:] }
        var result: [String: Attached] = [:]
        for image in images {
            guard let path = image["image-path"] as? String,
                  let entities = image["system-entities"] as? [[String: Any]] else { continue }
            let devices = entities.compactMap { $0["dev-entry"] as? String }
            guard let whole = devices.min(by: { $0.count < $1.count }) else { continue }
            let mount = entities.compactMap { $0["mount-point"] as? String }.first
            result[POSIX.normalize(path)] = Attached(device: String(whole.dropFirst(5)), mountPoint: mount)
        }
        return result
    }
}

/// Creates and attaches encrypted disk images. Uses `diskutil image` where
/// it exists (macOS 26 and later) and `hdiutil` otherwise. Passphrases go
/// in on stdin only, never on the command line.
enum DiskImageTool {
    static let hasDiskutilImage: Bool = {
        guard ProcessInfo.processInfo.environment["SHREDDER_FORCE_HDIUTIL"] == nil else { return false }
        let result = try? Command.run("/usr/sbin/diskutil", ["image"])
        return result.map { $0.output.contains("attach") || $0.errorOutput.contains("attach") } ?? false
    }()

    static func createEncrypted(at path: String, volumeName: String, size: Int64, passphrase: Data) throws {
        let megabytes = String(max(32, size >> 20)) + "m"
        if hasDiskutilImage {
            try Command.check("/usr/sbin/diskutil",
                              ["image", "create", "blank", "--encrypt", "--stdinpass", "--format", "UDSB",
                               "--size", megabytes, "--fs", "APFS", "--volumeName", volumeName, path],
                              stdin: passphrase)
        } else {
            try Command.check("/usr/bin/hdiutil",
                              ["create", "-size", megabytes, "-type", "SPARSEBUNDLE", "-fs", "APFS",
                               "-volname", volumeName, "-encryption", "AES-256", "-stdinpass", path],
                              stdin: passphrase + Data([0]))
        }
    }

    static func attachEncrypted(_ path: String, passphrase: Data) throws -> String {
        let result: CommandResult
        if hasDiskutilImage {
            result = try Command.check("/usr/sbin/diskutil", ["image", "attach", "--stdinpass", path], stdin: passphrase)
        } else {
            result = try Command.check("/usr/bin/hdiutil", ["attach", "-stdinpass", path], stdin: passphrase + Data([0]))
        }
        guard let mount = result.output.split(separator: "\n")
            .compactMap({ line -> String? in
                guard let range = line.range(of: "\t/") else { return nil }
                return String(line[line.index(after: range.lowerBound)...]).trimmingCharacters(in: .whitespaces)
            }).last else {
            throw ShredError.command(name: "attach", status: 0, message: "attached, but no volume was mounted")
        }
        return mount
    }

    static func detach(_ device: String, force: Bool) throws {
        let eject = try Command.run("/usr/sbin/diskutil", force ? ["eject", "force", device] : ["eject", device])
        if eject.succeeded { return }
        try Command.check("/usr/bin/hdiutil", force ? ["detach", device, "-force"] : ["detach", device])
    }
}
