import Foundation

public enum MediaKind: String, Codable, Sendable {
    /// Flash storage: SSD, USB stick, SD card.
    case solidState
    /// Spinning hard disk.
    case rotational
    /// The drive didn't say. Treated as flash for assurance purposes, so
    /// the tool never overclaims.
    case unknown
}

/// Everything ShredKit needs to know about the volume an item lives on.
public struct VolumeInfo: Codable, Sendable, Equatable {
    public var mountPoint: String
    /// e.g. "disk3s5". Nil for network shares.
    public var deviceIdentifier: String?
    /// Whole disks that physically hold this volume, e.g. ["disk0"].
    public var physicalDisks: [String]
    /// APFS container disk, e.g. "disk3".
    public var apfsContainer: String?
    /// File system type as reported by statfs: apfs, hfs, exfat, msdos, ntfs, smbfs, ...
    public var fsType: String
    public var volumeName: String?
    public var busProtocol: String
    public var media: MediaKind
    public var isInternal: Bool
    public var isNetwork: Bool
    public var isDiskImage: Bool
    /// The volume's data is encrypted (FileVault, or an encrypted APFS volume).
    public var isEncrypted: Bool
    public var isFileVault: Bool
    public var isReadOnly: Bool
    /// Part of the startup disk (the APFS container the Mac boots from).
    public var isBootContainer: Bool
    public var blockSize: Int

    public init(mountPoint: String, deviceIdentifier: String? = nil, physicalDisks: [String] = [],
                apfsContainer: String? = nil, fsType: String, volumeName: String? = nil,
                busProtocol: String = "", media: MediaKind = .unknown, isInternal: Bool = false,
                isNetwork: Bool = false, isDiskImage: Bool = false, isEncrypted: Bool = false,
                isFileVault: Bool = false, isReadOnly: Bool = false, isBootContainer: Bool = false,
                blockSize: Int = 4096) {
        self.mountPoint = mountPoint
        self.deviceIdentifier = deviceIdentifier
        self.physicalDisks = physicalDisks
        self.apfsContainer = apfsContainer
        self.fsType = fsType
        self.volumeName = volumeName
        self.busProtocol = busProtocol
        self.media = media
        self.isInternal = isInternal
        self.isNetwork = isNetwork
        self.isDiskImage = isDiskImage
        self.isEncrypted = isEncrypted
        self.isFileVault = isFileVault
        self.isReadOnly = isReadOnly
        self.isBootContainer = isBootContainer
        self.blockSize = blockSize
    }

    /// APFS never overwrites data in place when blocks are shared, and its
    /// metadata is always copy-on-write.
    public var isCopyOnWrite: Bool { fsType == "apfs" }

    /// SD cards are flash even when the reader doesn't report a medium type.
    public var isSDCard: Bool { busProtocol.localizedCaseInsensitiveContains("Secure Digital") }

    /// One line for humans, e.g. "internal SSD, APFS, encrypted (FileVault)".
    public var summary: String {
        if isNetwork { return "network share (\(fsType))" }
        var parts: [String] = []
        let where_ = isDiskImage ? "disk image" : (isInternal ? "internal" : "external")
        let what: String
        switch (isSDCard ? .solidState : media) {
        case .solidState: what = isSDCard ? "SD card" : "SSD/flash"
        case .rotational: what = "hard disk"
        case .unknown: what = "storage (type unknown)"
        }
        parts.append(isDiskImage ? where_ : "\(where_) \(what)")
        parts.append(fsDisplayName)
        if isFileVault {
            parts.append("encrypted (FileVault)")
        } else if isEncrypted {
            parts.append("encrypted")
        } else {
            parts.append("not encrypted")
        }
        if isReadOnly { parts.append("read-only") }
        return parts.joined(separator: ", ")
    }

    public var fsDisplayName: String {
        switch fsType {
        case "apfs": return "APFS"
        case "hfs": return "HFS+"
        case "exfat": return "exFAT"
        case "msdos": return "FAT"
        case "ntfs": return "NTFS"
        default: return fsType
        }
    }
}
