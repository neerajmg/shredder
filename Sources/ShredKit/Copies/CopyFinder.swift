import Foundation

/// Finds copies of an item that deleting it would leave behind: APFS
/// snapshots, Time Machine backups and cloud sync.
public final class CopyFinder: CopyChecking, @unchecked Sendable {
    let inspector: VolumeInspector
    let homeDirectory: String
    private let lock = NSLock()
    private var snapshotCache: [String: [Snapshot]] = [:]
    private var timeMachineCache: TimeMachineInfo??

    public init(inspector: VolumeInspector, homeDirectory: String = UserContext.current().homeDirectory) {
        self.inspector = inspector
        self.homeDirectory = homeDirectory
    }

    public func findCopies(path: String, volume: VolumeInfo, earliestBirth: Date) -> [CopyFinding] {
        var findings: [CopyFinding] = []
        if let snapshots = snapshotFinding(volume: volume, since: earliestBirth) { findings.append(snapshots) }
        if let backup = timeMachineFinding(path: path, volume: volume, since: earliestBirth) { findings.append(backup) }
        if let cloud = cloudFinding(path: path) { findings.append(cloud) }
        return findings
    }

    // MARK: - Snapshots

    public struct Snapshot: Sendable, Equatable {
        public let name: String
        /// Parsed from Time Machine snapshot names; nil for other snapshots.
        public let date: Date?
    }

    /// Snapshots of an APFS volume. Works without admin rights.
    public func snapshots(of volume: VolumeInfo) -> [Snapshot] {
        guard volume.fsType == "apfs" else { return [] }
        lock.lock()
        if let cached = snapshotCache[volume.mountPoint] {
            lock.unlock()
            return cached
        }
        lock.unlock()
        var result: [Snapshot] = []
        if let d = try? Command.plist("/usr/sbin/diskutil", ["apfs", "listSnapshots", "-plist", volume.mountPoint]),
           let list = d["Snapshots"] as? [[String: Any]] {
            result = list.compactMap { entry in
                guard let name = entry["SnapshotName"] as? String else { return nil }
                return Snapshot(name: name, date: Self.timeMachineSnapshotDate(name))
            }
        }
        lock.lock()
        snapshotCache[volume.mountPoint] = result
        lock.unlock()
        return result
    }

    /// "com.apple.TimeMachine.2026-12-11-120000.local" -> that date.
    static func timeMachineSnapshotDate(_ name: String) -> Date? {
        guard let range = name.range(of: #"\d{4}-\d{2}-\d{2}-\d{6}"#, options: .regularExpression) else { return nil }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd-HHmmss"
        return formatter.date(from: String(name[range]))
    }

    func snapshotFinding(volume: VolumeInfo, since birth: Date) -> CopyFinding? {
        // Snapshots taken before the item existed can't contain it. Snapshots
        // without a date in their name might.
        let relevant = snapshots(of: volume).filter { snapshot in
            guard let date = snapshot.date else { return true }
            return date >= birth.addingTimeInterval(-60)
        }
        guard !relevant.isEmpty else { return nil }
        let timeMachine = relevant.filter { $0.name.hasPrefix("com.apple.TimeMachine.") }
        let detail = "\(relevant.count) APFS snapshot(s) of this volume may hold a copy"
            + (timeMachine.count == relevant.count ? " (Time Machine local snapshots)" : "")
        return CopyFinding(kind: .localSnapshot, detail: detail,
                           remedy: "Purge the snapshots (needs your admin password): shredder copies --purge-snapshots",
                           toolCanResolve: true, identifiers: relevant.map(\.name))
    }

    // MARK: - Time Machine

    public struct TimeMachineInfo: Sendable, Equatable {
        public struct Destination: Sendable, Equatable {
            public let name: String
            public let id: String
            public let kind: String
            public let mountPoint: String?
        }

        public let destinations: [Destination]
    }

    public func timeMachine() -> TimeMachineInfo? {
        lock.lock()
        if let cached = timeMachineCache {
            lock.unlock()
            return cached
        }
        lock.unlock()
        var info: TimeMachineInfo?
        if let d = try? Command.plist("/usr/bin/tmutil", ["destinationinfo", "-X"]),
           let list = d["Destinations"] as? [[String: Any]], !list.isEmpty {
            info = TimeMachineInfo(destinations: list.map {
                TimeMachineInfo.Destination(name: $0["Name"] as? String ?? "unnamed",
                                            id: $0["ID"] as? String ?? "",
                                            kind: $0["Kind"] as? String ?? "",
                                            mountPoint: $0["MountPoint"] as? String)
            })
        }
        lock.lock()
        timeMachineCache = .some(info)
        lock.unlock()
        return info
    }

    /// Folders Time Machine never backs up.
    func isExcludedByDefault(_ path: String) -> Bool {
        let defaults = ["/private/tmp", "/private/var/folders", homeDirectory + "/Library/Caches",
                        homeDirectory + "/.Trash"]
        return defaults.contains { path == $0 || path.hasPrefix($0 + "/") }
    }

    func timeMachineFinding(path: String, volume: VolumeInfo, since birth: Date) -> CopyFinding? {
        guard let info = timeMachine(), volume.isBootContainer else { return nil }
        guard !isExcludedByDefault(path) else { return nil }
        if let result = try? Command.run("/usr/bin/tmutil", ["isexcluded", path]),
           result.output.contains("[Excluded]") {
            return nil
        }
        let names = info.destinations.map { "'\($0.name)'" }.joined(separator: ", ")
        let connected = info.destinations.contains { $0.mountPoint != nil }
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .none
        let detail = "Time Machine (\(names)) may hold copies in backups made since \(formatter.string(from: birth))"
            + (connected ? "" : "; the backup disk isn't connected, so they can't be checked")
        let remedy = connected
            ? "Delete the backups made since that date (Time Machine can't remove single files): Time Machine > Browse Time Machine Backups, select a backup, then Delete Backup; or sudo tmutil delete -d <backup disk> -t <backup>"
            : "Connect the backup disk, then delete the backups made since that date (Time Machine can't remove single files)"
        return CopyFinding(kind: .timeMachine, detail: detail, remedy: remedy, toolCanResolve: false,
                           identifiers: info.destinations.map(\.id))
    }

    // MARK: - Cloud

    func cloudFinding(path: String) -> CopyFinding? {
        let mobileDocuments = homeDirectory + "/Library/Mobile Documents"
        let cloudStorage = homeDirectory + "/Library/CloudStorage/"
        var provider: String?
        if path.hasPrefix(mobileDocuments + "/") {
            provider = "iCloud Drive"
        } else if path.hasPrefix(cloudStorage) {
            let folder = path.dropFirst(cloudStorage.count).split(separator: "/").first.map(String.init) ?? "a cloud service"
            provider = Self.providerName(folder)
        } else if let values = try? URL(fileURLWithPath: path).resourceValues(forKeys: [.isUbiquitousItemKey]),
                  values.isUbiquitousItem == true {
            provider = "iCloud Drive"
        } else if hasDropboxAncestor(path) {
            provider = "Dropbox"
        }
        guard let provider else { return nil }
        let remedy = provider == "iCloud Drive"
            ? "After shredding, delete it from Recently Deleted on iCloud.com (kept 30 days). Turn on Advanced Data Protection so iCloud copies are end-to-end encrypted"
            : "After shredding, empty \(provider)'s trash and version history on its website"
        return CopyFinding(kind: .cloud, detail: "Synced by \(provider): the cloud keeps its own copy, out of this tool's reach",
                           remedy: remedy, identifiers: [provider])
    }

    /// "GoogleDrive-name@example.com" -> "Google Drive". Account names stay out of messages.
    static func providerName(_ folder: String) -> String {
        let base = folder.split(separator: "-").first.map(String.init) ?? folder
        switch base.lowercased() {
        case "googledrive": return "Google Drive"
        case "onedrive": return "OneDrive"
        case "dropbox": return "Dropbox"
        case "box": return "Box"
        default: return base
        }
    }

    private func hasDropboxAncestor(_ path: String) -> Bool {
        var current = POSIX.parent(of: path)
        while current.count > homeDirectory.count && current.hasPrefix(homeDirectory) {
            if POSIX.exists(current + "/.dropbox") || POSIX.exists(current + "/.dropbox.cache") { return true }
            current = POSIX.parent(of: current)
        }
        return false
    }
}
