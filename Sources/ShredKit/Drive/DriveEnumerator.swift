import Darwin
import Foundation

public struct DriveVolume: Codable, Sendable, Equatable {
    public var identifier: String
    public var name: String?
    public var fsType: String?
    public var mountPoint: String?
    public var isEncrypted: Bool
    public var isAPFS: Bool
}

/// A whole drive that could be wiped, with the reason if it can't.
public struct DriveInfo: Codable, Sendable, Equatable {
    public var identity: DiskIdentity
    public var media: MediaKind
    public var volumes: [DriveVolume]
    public var isTimeMachineDisk: Bool
    /// Why this drive can't be wiped. Nil if it can.
    public var refusal: String?

    public var hasEncryptedVolumes: Bool { volumes.contains { $0.isEncrypted } }
    public var allVolumesEncrypted: Bool { !volumes.isEmpty && volumes.allSatisfy { $0.isEncrypted } }
}

public enum DriveEnumerator {
    /// Whole drives that are candidates for wiping (external, physical;
    /// disk images too when allowed, for testing). Internal drives are
    /// listed with a refusal so the user sees why.
    public static func list(includeDiskImages: Bool, inspector: VolumeInspector,
                            user: UserContext = .current()) -> [DriveInfo] {
        guard let d = try? Command.plist("/usr/sbin/diskutil", ["list", "-plist"]),
              let wholeDisks = d["WholeDisks"] as? [String] else { return [] }
        return wholeDisks.compactMap { name in
            guard let info = try? Command.plist("/usr/sbin/diskutil", ["info", "-plist", name]) else { return nil }
            // Synthesized APFS containers are views of a physical drive, not drives.
            let isImage = (info["BusProtocol"] as? String) == "Disk Image"
            if (info["VirtualOrPhysical"] as? String) == "Virtual" && !isImage { return nil }
            if isImage && !includeDiskImages { return nil }
            return describe(name, diskutilInfo: info, includeDiskImages: includeDiskImages, inspector: inspector,
                            user: user)
        }
    }

    public static func describe(_ bsdName: String, includeDiskImages: Bool, inspector: VolumeInspector,
                                user: UserContext = .current()) -> DriveInfo? {
        guard let info = try? Command.plist("/usr/sbin/diskutil", ["info", "-plist", bsdName]) else { return nil }
        return describe(bsdName, diskutilInfo: info, includeDiskImages: includeDiskImages, inspector: inspector,
                        user: user)
    }

    private static func describe(_ bsdName: String, diskutilInfo info: [String: Any], includeDiskImages: Bool,
                                 inspector: VolumeInspector, user: UserContext) -> DriveInfo? {
        guard let identity = DiskIdentity.capture(bsdName) else { return nil }
        let removable = info["RemovableMedia"] as? Bool ?? false
        let media: MediaKind
        if identity.isDiskImage {
            media = .unknown
        } else if removable || (identity.busProtocol ?? "").localizedCaseInsensitiveContains("Secure Digital") {
            media = .solidState
        } else if let solid = info["SolidState"] as? Bool {
            media = solid ? .solidState : .rotational
        } else {
            media = .unknown
        }
        let volumes = self.volumes(on: identity.bsdName)
        // Match Time Machine destinations by mount point: names aren't unique
        // (a backup disk is often called "Macintosh HD" too).
        let timeMachineMounts = Set(CopyFinder(inspector: inspector, homeDirectory: user.homeDirectory)
            .timeMachine()?.destinations.compactMap(\.mountPoint) ?? [])
        let isTimeMachine = volumes.contains { $0.mountPoint.map(timeMachineMounts.contains) ?? false }
        let refusal = DriveSafety.refusal(identity: identity, allowDiskImages: includeDiskImages,
                                          inspector: inspector, user: user)
        return DriveInfo(identity: identity, media: media, volumes: volumes, isTimeMachineDisk: isTimeMachine,
                         refusal: refusal)
    }

    /// Volumes on a drive, including APFS volumes inside its containers.
    public static func volumes(on bsdName: String) -> [DriveVolume] {
        guard let d = try? Command.plist("/usr/sbin/diskutil", ["list", "-plist", bsdName]),
              let all = d["AllDisksAndPartitions"] as? [[String: Any]] else { return [] }
        var result: [DriveVolume] = []
        var containers: [String] = []
        for disk in all {
            for partition in (disk["Partitions"] as? [[String: Any]] ?? []) {
                guard let id = partition["DeviceIdentifier"] as? String else { continue }
                if (partition["Content"] as? String) == "Apple_APFS" {
                    if let info = try? Command.plist("/usr/sbin/diskutil", ["info", "-plist", id]),
                       let container = info["APFSContainerReference"] as? String {
                        containers.append(container)
                    }
                    continue
                }
                if partition["VolumeName"] != nil || partition["MountPoint"] != nil {
                    result.append(volume(id))
                }
            }
            // A drive formatted without a partition map has its volume on the whole disk.
            if (disk["Partitions"] as? [[String: Any]] ?? []).isEmpty, disk["VolumeName"] != nil,
               let id = disk["DeviceIdentifier"] as? String {
                result.append(volume(id))
            }
        }
        for container in containers {
            guard let c = try? Command.plist("/usr/sbin/diskutil", ["list", "-plist", container]),
                  let list = c["AllDisksAndPartitions"] as? [[String: Any]] else { continue }
            for disk in list {
                for apfsVolume in (disk["APFSVolumes"] as? [[String: Any]] ?? []) {
                    if let id = apfsVolume["DeviceIdentifier"] as? String { result.append(volume(id)) }
                }
            }
        }
        return result
    }

    private static func volume(_ identifier: String) -> DriveVolume {
        let info = (try? Command.plist("/usr/sbin/diskutil", ["info", "-plist", identifier])) ?? [:]
        let fs = info["FilesystemType"] as? String
        let mount = (info["MountPoint"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let name = (info["VolumeName"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let encrypted = (info["Encryption"] as? Bool ?? false) || (info["FileVault"] as? Bool ?? false)
        return DriveVolume(identifier: identifier, name: name, fsType: fs, mountPoint: mount,
                           isEncrypted: encrypted, isAPFS: fs == "apfs")
    }
}

/// Rules for which whole drives may be wiped.
public enum DriveSafety {
    public static func refusal(identity: DiskIdentity, allowDiskImages: Bool, inspector: VolumeInspector,
                               user: UserContext) -> String? {
        if !identity.isWhole {
            return "Choose a whole drive (like disk4), not a partition or volume"
        }
        if identity.isDiskImage && !allowDiskImages {
            return "This is a disk image. Delete the image file instead"
        }
        if identity.isInternal && !identity.isDiskImage {
            return "Internal drives are never wiped here. To erase this Mac, use Erase All Content and Settings (System Settings > General > Transfer or Reset): it destroys the encryption keys, which is Certain"
        }
        let boot = inspector.bootDisks()
        if boot.physical.contains(identity.bsdName) || boot.container == identity.bsdName {
            return "This drive holds the startup disk"
        }
        if let home = try? inspector.volume(forPath: user.homeDirectory),
           home.physicalDisks.contains(identity.bsdName) {
            return "Your home folder is on this drive"
        }
        let executable = CommandLine.arguments.first.map {
            $0.hasPrefix("/") ? $0 : FileManager.default.currentDirectoryPath + "/" + $0
        }
        if let executable, let volume = try? inspector.volume(forPath: executable),
           volume.physicalDisks.contains(identity.bsdName) {
            return "Shredder itself is running from this drive. Run it from your Mac's internal disk"
        }
        return nil
    }
}
