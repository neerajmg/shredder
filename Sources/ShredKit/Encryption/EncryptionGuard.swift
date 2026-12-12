import Foundation

/// Checks that storage is encrypted, because encryption is what turns every
/// later deletion into a safe one: leftovers are ciphertext.
public enum EncryptionGuard {
    public struct Item: Codable, Sendable, Equatable {
        public enum Kind: String, Codable, Sendable {
            case startupDisk, externalVolume, timeMachine
        }

        public var kind: Kind
        public var name: String
        /// Nil when it couldn't be checked (for example, disk not connected).
        public var encrypted: Bool?
        public var detail: String
        public var advice: String?
    }

    public static func check(inspector: VolumeInspector, user: UserContext = .current()) -> [Item] {
        var items: [Item] = []

        if let home = try? inspector.volume(forPath: user.homeDirectory) {
            items.append(Item(kind: .startupDisk, name: "This Mac's internal disk", encrypted: home.isFileVault,
                              detail: home.isFileVault ? "FileVault is on" : "FileVault is off",
                              advice: home.isFileVault ? nil
                                : "Turn on FileVault: System Settings > Privacy & Security > FileVault"))
        }

        let finder = CopyFinder(inspector: inspector, homeDirectory: user.homeDirectory)
        let timeMachine = finder.timeMachine()
        let timeMachineMounts = Set(timeMachine?.destinations.compactMap(\.mountPoint) ?? [])

        let keys: [URLResourceKey] = [.volumeIsInternalKey, .volumeIsLocalKey]
        let urls = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: keys,
                                                         options: [.skipHiddenVolumes]) ?? []
        for url in urls {
            guard let volume = try? inspector.volume(forPath: url.path),
                  !volume.isInternal, !volume.isNetwork, !volume.isDiskImage, !volume.isReadOnly else { continue }
            if timeMachineMounts.contains(volume.mountPoint) { continue }
            items.append(externalItem(volume))
        }

        for destination in timeMachine?.destinations ?? [] {
            if let mount = destination.mountPoint, let volume = try? inspector.volume(forPath: mount) {
                items.append(Item(kind: .timeMachine, name: "Time Machine: \(destination.name)", encrypted: volume.isEncrypted,
                                  detail: volume.isEncrypted ? "Backups are encrypted" : "Backups are NOT encrypted",
                                  advice: volume.isEncrypted ? nil
                                    : "Anyone with this disk can read your backed-up files, including ones you shredded. Erase it and set it up again with \"Encrypt backups\" ticked (Time Machine settings)"))
            } else {
                items.append(Item(kind: .timeMachine, name: "Time Machine: \(destination.name)", encrypted: nil,
                                  detail: "Not connected, so it can't be checked",
                                  advice: "Connect it and run this check again. Backups keep copies of files you later shred; they must be encrypted"))
            }
        }
        return items
    }

    static func externalItem(_ volume: VolumeInfo) -> Item {
        let name = volume.volumeName ?? volume.mountPoint
        if volume.isEncrypted {
            return Item(kind: .externalVolume, name: name, encrypted: true, detail: "\(volume.fsDisplayName), encrypted",
                        advice: nil)
        }
        let advice: String
        switch volume.fsType {
        case "exfat", "msdos":
            advice = "\(volume.fsDisplayName) can't be encrypted (it's the format Windows and Macs share). Keep sensitive files in a Shredder container on it, or wipe it and reformat as encrypted APFS (Mac only)"
        case "apfs":
            advice = "Encrypt it (Finder: right-click > Encrypt). That protects new data only: anything already written unencrypted may survive in the drive's spare cells. To start clean, wipe the drive and reformat it as encrypted APFS"
        default:
            advice = "Wipe the drive and reformat it as encrypted APFS"
        }
        return Item(kind: .externalVolume, name: name, encrypted: false,
                    detail: "\(volume.fsDisplayName), not encrypted (\(volume.summary))", advice: advice)
    }
}
