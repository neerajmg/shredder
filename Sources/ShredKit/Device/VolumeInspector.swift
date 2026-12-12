import Darwin
import Foundation

/// Finds out which volume a path lives on and what kind of storage holds it.
/// Results are cached per mount point.
public final class VolumeInspector: @unchecked Sendable {
    private let lock = NSLock()
    private var cache: [String: VolumeInfo] = [:]
    private var bootInfo: (container: String?, physical: [String])?

    public init() {}

    /// The volume holding `path`. For a symlink, the volume holding the link
    /// itself (not its target).
    public func volume(forPath path: String) throws -> VolumeInfo {
        var target = path
        if let st = try? POSIX.lstat(path), st.isSymlink {
            target = POSIX.parent(of: path)
        }
        var fs = statfs()
        guard statfs(target, &fs) == 0 else {
            throw ShredError.posix(operation: "statfs", path: target, code: errno)
        }
        let mountPoint = String(fixedCString: fs.f_mntonname)
        lock.lock()
        if let cached = cache[mountPoint] {
            lock.unlock()
            return cached
        }
        lock.unlock()

        let info = inspect(mountPoint: mountPoint,
                           fsType: String(fixedCString: fs.f_fstypename),
                           flags: fs.f_flags,
                           blockSize: Int(fs.f_bsize))
        lock.lock()
        cache[mountPoint] = info
        lock.unlock()
        return info
    }

    /// Forget cached results (after mounting, erasing or reformatting).
    public func invalidate() {
        lock.lock()
        cache.removeAll()
        lock.unlock()
    }

    /// The startup disk's APFS container and the physical disks under it.
    public func bootDisks() -> (container: String?, physical: [String]) {
        lock.lock()
        if let bootInfo {
            lock.unlock()
            return bootInfo
        }
        lock.unlock()
        var result: (container: String?, physical: [String]) = (nil, [])
        if let d = try? Command.plist("/usr/sbin/diskutil", ["info", "-plist", "/"]) {
            result.container = d["APFSContainerReference"] as? String
            result.physical = Self.physicalDisks(from: d)
        }
        lock.lock()
        bootInfo = result
        lock.unlock()
        return result
    }

    private func inspect(mountPoint: String, fsType: String, flags: UInt32, blockSize: Int) -> VolumeInfo {
        let isLocal = flags & UInt32(MNT_LOCAL) != 0
        let readOnly = flags & UInt32(MNT_RDONLY) != 0
        let networkTypes: Set<String> = ["smbfs", "nfs", "afpfs", "webdav", "cifs", "ftp"]
        if !isLocal || networkTypes.contains(fsType) {
            return VolumeInfo(mountPoint: mountPoint, fsType: fsType, busProtocol: "Network",
                              isNetwork: true, isReadOnly: readOnly, blockSize: blockSize)
        }
        guard let d = try? Command.plist("/usr/sbin/diskutil", ["info", "-plist", mountPoint]) else {
            // Unknown local file system: assume nothing, so assurance stays low.
            return VolumeInfo(mountPoint: mountPoint, fsType: fsType, isReadOnly: readOnly, blockSize: blockSize)
        }
        return Self.volumeInfo(fromDiskutil: d, mountPoint: mountPoint, fsType: fsType, readOnly: readOnly,
                               blockSize: blockSize, bootContainer: bootDisks().container)
    }

    /// Builds a VolumeInfo from `diskutil info -plist` output. Separate and
    /// static so the classification rules can be unit-tested.
    public static func volumeInfo(fromDiskutil d: [String: Any], mountPoint: String, fsType: String,
                                  readOnly: Bool, blockSize: Int, bootContainer: String?) -> VolumeInfo {
        let bus = d["BusProtocol"] as? String ?? ""
        let removableMedia = d["RemovableMedia"] as? Bool ?? false
        let media: MediaKind
        if removableMedia || bus.localizedCaseInsensitiveContains("Secure Digital") {
            // USB sticks and memory cards report removable media; they are flash
            // even when they claim otherwise.
            media = .solidState
        } else if let solidState = d["SolidState"] as? Bool {
            media = solidState ? .solidState : .rotational
        } else {
            media = .unknown
        }
        let container = d["APFSContainerReference"] as? String
        let writable = d["WritableVolume"] as? Bool ?? !readOnly
        return VolumeInfo(
            mountPoint: mountPoint,
            deviceIdentifier: d["DeviceIdentifier"] as? String,
            physicalDisks: physicalDisks(from: d),
            apfsContainer: container,
            fsType: fsType,
            volumeName: (d["VolumeName"] as? String).flatMap { $0.isEmpty ? nil : $0 },
            busProtocol: bus,
            media: media,
            isInternal: d["Internal"] as? Bool ?? false,
            isNetwork: false,
            isDiskImage: bus == "Disk Image",
            isEncrypted: (d["Encryption"] as? Bool ?? false) || (d["FileVault"] as? Bool ?? false),
            isFileVault: d["FileVault"] as? Bool ?? false,
            isReadOnly: readOnly || !writable,
            isBootContainer: container != nil && container == bootContainer,
            blockSize: blockSize)
    }

    static func physicalDisks(from d: [String: Any]) -> [String] {
        if let stores = d["APFSPhysicalStores"] as? [[String: Any]], !stores.isEmpty {
            return stores.compactMap { ($0["APFSPhysicalStore"] as? String).map(wholeDisk) }
        }
        if let whole = d["ParentWholeDisk"] as? String {
            return [whole]
        }
        return []
    }

    /// "disk0s2" -> "disk0".
    public static func wholeDisk(_ identifier: String) -> String {
        guard identifier.hasPrefix("disk") else { return identifier }
        let digits = identifier.dropFirst(4).prefix { $0.isNumber }
        return "disk" + digits
    }
}
