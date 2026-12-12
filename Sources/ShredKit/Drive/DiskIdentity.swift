import DiskArbitration
import Foundation
import IOKit

/// What identifies a physical drive, beyond its "diskN" name. BSD names are
/// handed out in attach order, so after unplugging and replugging, "disk4"
/// can be a different drive. Every destructive step re-captures the identity
/// and refuses to continue if anything differs from what the user chose.
public struct DiskIdentity: Codable, Sendable, Equatable {
    public var bsdName: String
    public var mediaSize: Int64
    public var blockSize: Int
    public var model: String?
    public var vendor: String?
    public var serial: String?
    /// Where the device sits in the I/O registry (changes if it moves port).
    public var devicePath: String?
    public var busProtocol: String?
    public var isWhole: Bool
    public var isInternal: Bool
    public var isRemovable: Bool
    public var mediaName: String?

    public var isDiskImage: Bool {
        busProtocol == "Disk Image" || model == "Disk Image"
    }

    /// Human-readable name, e.g. "Samsung T7 (USB, 1 TB)".
    public var displayName: String {
        let name = [vendor, model].compactMap { $0?.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }.joined(separator: " ")
        let size = ByteCountFormatter.string(fromByteCount: mediaSize, countStyle: .file)
        let bus = busProtocol ?? "unknown bus"
        return "\(name.isEmpty ? (mediaName ?? bsdName) : name) (\(bus), \(size))"
    }

    /// Same physical drive and same size. The partition layout may differ
    /// (it changes during a wipe), so it isn't compared.
    public func isSameDrive(as other: DiskIdentity) -> Bool {
        bsdName == other.bsdName && mediaSize == other.mediaSize && blockSize == other.blockSize
            && model == other.model && vendor == other.vendor && serial == other.serial
            && devicePath == other.devicePath && busProtocol == other.busProtocol
            && isWhole == other.isWhole && isInternal == other.isInternal
    }

    public static func capture(_ bsdName: String) -> DiskIdentity? {
        let name = bsdName.hasPrefix("/dev/") ? String(bsdName.dropFirst(5)) : bsdName
        guard let session = DASessionCreate(kCFAllocatorDefault),
              let disk = DADiskCreateFromBSDName(kCFAllocatorDefault, session, name),
              let description = DADiskCopyDescription(disk) as? [String: Any] else {
            return nil
        }
        func string(_ key: CFString) -> String? {
            (description[key as String] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        func bool(_ key: CFString) -> Bool {
            (description[key as String] as? Bool) ?? false
        }
        let size = (description[kDADiskDescriptionMediaSizeKey as String] as? NSNumber)?.int64Value ?? 0
        let blockSize = (description[kDADiskDescriptionMediaBlockSizeKey as String] as? NSNumber)?.intValue ?? 512
        return DiskIdentity(
            bsdName: name,
            mediaSize: size,
            blockSize: blockSize,
            model: string(kDADiskDescriptionDeviceModelKey),
            vendor: string(kDADiskDescriptionDeviceVendorKey),
            serial: serialNumber(of: disk),
            devicePath: string(kDADiskDescriptionDevicePathKey),
            busProtocol: string(kDADiskDescriptionDeviceProtocolKey),
            isWhole: bool(kDADiskDescriptionMediaWholeKey),
            isInternal: bool(kDADiskDescriptionDeviceInternalKey),
            isRemovable: bool(kDADiskDescriptionMediaRemovableKey),
            mediaName: string(kDADiskDescriptionMediaNameKey))
    }

    private static func serialNumber(of disk: DADisk) -> String? {
        let media = DADiskCopyIOMedia(disk)
        guard media != 0 else { return nil }
        defer { IOObjectRelease(media) }
        let options = IOOptionBits(kIORegistryIterateRecursively | kIORegistryIterateParents)
        for key in ["USB Serial Number", "kUSBSerialNumberString", "Serial Number"] {
            if let value = IORegistryEntrySearchCFProperty(media, kIOServicePlane, key as CFString,
                                                           kCFAllocatorDefault, options) as? String {
                let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { return trimmed }
            }
        }
        if let characteristics = IORegistryEntrySearchCFProperty(media, kIOServicePlane, "Device Characteristics" as CFString,
                                                                 kCFAllocatorDefault, options) as? [String: Any],
           let value = characteristics["Serial Number"] as? String {
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
        }
        return nil
    }
}

/// Refuses mounts of one drive's volumes while it is being wiped, so macOS
/// can't attach a file system that would write to the disk mid-wipe.
public final class MountBlocker: @unchecked Sendable {
    private let session: DASession
    private let queue = DispatchQueue(label: "shredder.mount-blocker")
    private let context: UnsafeMutableRawPointer
    private var registered = false

    /// Denies mounting the blocked disk ("disk4") and its slices ("disk4s1").
    /// The blocked name arrives as the context pointer.
    private static let approval: DADiskMountApprovalCallback = { disk, context in
        guard let context, let raw = DADiskGetBSDName(disk) else { return nil }
        let blocked = Unmanaged<NSString>.fromOpaque(context).takeUnretainedValue() as String
        let name = String(cString: raw)
        guard name == blocked || name.hasPrefix(blocked + "s") else { return nil }
        return Unmanaged.passRetained(
            DADissenterCreate(kCFAllocatorDefault, DAReturn(kDAReturnBusy), "Being wiped by Shredder" as CFString))
    }

    public init?(bsdName: String) {
        guard let session = DASessionCreate(kCFAllocatorDefault) else { return nil }
        self.session = session
        context = UnsafeMutableRawPointer(Unmanaged.passRetained(bsdName as NSString).toOpaque())
        DASessionSetDispatchQueue(session, queue)
        DARegisterDiskMountApprovalCallback(session, nil, MountBlocker.approval, context)
        registered = true
    }

    public func release() {
        guard registered else { return }
        registered = false
        DAUnregisterCallback(session, unsafeBitCast(MountBlocker.approval, to: UnsafeMutableRawPointer.self),
                                     context)
        DASessionSetDispatchQueue(session, nil)
        Unmanaged<NSString>.fromOpaque(context).release()
    }

    deinit { release() }
}
