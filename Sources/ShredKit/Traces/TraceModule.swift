import Darwin
import Foundation

/// What a trace module found (scan) or did (clean).
public struct TraceResult: Codable, Sendable, Equatable {
    public var module: String
    public var title: String
    /// Items found (scan) or removed (clean).
    public var count: Int
    public var detail: String
    /// The module couldn't look: missing Full Disk Access or admin rights.
    public var blocked: String?
    public var errors: [String]

    public init(module: String, title: String, count: Int, detail: String, blocked: String? = nil, errors: [String] = []) {
        self.module = module
        self.title = title
        self.count = count
        self.detail = detail
        self.blocked = blocked
        self.errors = errors
    }
}

public struct TraceContext: Sendable {
    public let user: UserContext
    /// File names to look for in histories (targeted modules).
    public let names: [String]
    /// Targeted modules clear everything rather than only matching entries.
    public let everything: Bool
    public let shredder: FileShredder?
    public let inspector: VolumeInspector
    /// Which of the given apps are running (apps must be closed before their
    /// databases are edited). Replaceable for tests.
    public let runningApps: @Sendable ([String]) -> [String]

    public init(user: UserContext, names: [String], everything: Bool, shredder: FileShredder?, inspector: VolumeInspector,
                runningApps: @escaping @Sendable ([String]) -> [String] = TraceFiles.runningApps) {
        self.user = user
        self.names = names
        self.everything = everything
        self.shredder = shredder
        self.inspector = inspector
        self.runningApps = runningApps
    }

    var home: String { user.homeDirectory }

    /// True when any of the names appears in `text`.
    func matches(_ text: String) -> Bool {
        everything || names.contains { !$0.isEmpty && text.localizedCaseInsensitiveContains($0) }
    }
}

/// One place where macOS or apps keep traces of files.
public protocol TraceModule: Sendable {
    var id: String { get }
    var title: String { get }
    /// What it is, in plain words.
    var explanation: String { get }
    /// Only runs when asked for by name.
    var optIn: Bool { get }
    var needsAdmin: Bool { get }
    /// Only matching entries are removed, so names (or --everything) are needed.
    var targeted: Bool { get }
    func scan(_ context: TraceContext) -> TraceResult
    func clean(_ context: TraceContext) -> TraceResult
}

extension TraceModule {
    public var optIn: Bool { false }
    public var needsAdmin: Bool { false }
    public var targeted: Bool { false }

    func result(_ count: Int, _ detail: String, blocked: String? = nil, errors: [String] = []) -> TraceResult {
        TraceResult(module: id, title: title, count: count, detail: detail, blocked: blocked, errors: errors)
    }

    func adminBlocked() -> TraceResult? {
        needsAdmin && getuid() != 0 ? result(0, "", blocked: "Needs admin rights (run with sudo)") : nil
    }
}

public enum TraceRegistry {
    public static let all: [TraceModule] = [
        QuickLookModule(), RecentItemsModule(), QuarantineModule(), ClipboardModule(), TrashModule(),
        ExternalDebrisModule(), BrowserHistoryModule(), ShellHistoryModule(), AutosaveModule(),
        FSEventsModule(), SpotlightModule(), SystemLogModule(),
    ]

    public static var defaults: [TraceModule] { all.filter { !$0.optIn } }

    /// Names too generic to search histories for: they would match
    /// unrelated entries.
    static let genericNames: Set<String> = ["index.html", "readme", "readme.md", "untitled", "document", "download",
                                             "image.png", "image.jpg", "screenshot", ".ds_store"]

    /// File names worth searching histories for: 5 characters or longer, at
    /// least 4 before the extension, and not generic. At most 300, to keep
    /// queries reasonable.
    public static func searchableNames(_ names: [String]) -> [String] {
        var seen = Set<String>()
        return names.filter { name in
            let key = name.lowercased()
            let stem = (name as NSString).deletingPathExtension
            guard name.count >= 5, stem.count >= 4, !genericNames.contains(key), !key.hasPrefix("untitled"),
                  !seen.contains(key)
            else { return false }
            seen.insert(key)
            return true
        }.prefix(300).map { $0 }
    }

    /// The quiet cleanup that follows a shred: removes traces that name the
    /// deleted files (thumbnails, download records, Terminal and browser
    /// history). Recent-items lists are left alone: they can only be cleared
    /// as a whole. Places that are blocked (no Full Disk Access, browser
    /// open) are skipped silently and show up in the results only.
    public static func cleanAfterShred(names: [String], user: UserContext, inspector: VolumeInspector,
                                       runningApps: @escaping @Sendable ([String]) -> [String] = TraceFiles.runningApps)
        -> [TraceResult] {
        let wholeCache = TraceContext(user: user, names: [], everything: false, shredder: nil, inspector: inspector,
                                      runningApps: runningApps)
        var results = [QuickLookModule().clean(wholeCache)]
        let usable = searchableNames(names)
        guard !usable.isEmpty else { return results }
        let context = TraceContext(user: user, names: usable, everything: false, shredder: nil, inspector: inspector,
                                   runningApps: runningApps)
        let targeted: [TraceModule] = [QuarantineModule(), ShellHistoryModule(), BrowserHistoryModule()]
        results += targeted.map { $0.clean(context) }
        return results
    }

    public static func modules(named ids: [String]) throws -> [TraceModule] {
        try ids.map { id in
            guard let module = all.first(where: { $0.id == id }) else {
                throw ShredError.invalidArgument("Unknown trace module '\(id)'. Known: \(all.map(\.id).joined(separator: ", "))")
            }
            return module
        }
    }

    /// Places this tool can't reach. Shown after every cleanup so nobody
    /// mistakes "reduced" for "removed everywhere".
    public static let unreachable = [
        "Cloud servers (iCloud, Google Drive, Dropbox, OneDrive...) and other devices that sync with them",
        "Backups on disks that aren't connected, and Time Machine backups (single files can't be removed from them)",
        "Copies sent by email or chat, and attachments saved by those apps",
        "Private caches of apps this tool doesn't know about",
        "The memory of a running, unlocked Mac (shut down, don't just sleep, when it matters)",
    ]
}

/// Whether this process has Full Disk Access (it can read a protected folder).
public enum FullDiskAccess {
    public static func granted(home: String) -> Bool {
        let probe = home + "/Library/Safari"
        guard POSIX.exists(probe) else { return true }
        return (try? POSIX.listDirectory(probe)) != nil
    }
}

// MARK: - Helpers

public enum TraceFiles {
    /// Regular files under `path`, not following links. Nil if unreadable.
    static func files(under path: String) -> [String]? {
        guard POSIX.exists(path) else { return [] }
        guard let walk = try? TreeWalker.postOrder(path) else { return nil }
        if walk.skipped.contains(where: { $0.path == path }) { return nil } // the folder itself is unreadable
        return walk.entries.filter { $0.kind == .file }.map(\.path)
    }

    /// Shreds paths with the tool's own shredder (device-aware), or deletes them.
    static func shred(_ paths: [String], _ context: TraceContext) -> (removed: Int, errors: [String]) {
        guard !paths.isEmpty else { return (0, []) }
        if let shredder = context.shredder {
            let report = shredder.execute(shredder.plan(paths: paths))
            return (report.succeededCount, report.items.filter { !$0.succeeded }.compactMap(\.message))
        }
        var removed = 0
        var errors: [String] = []
        for path in paths {
            do {
                try FileManager.default.removeItem(atPath: path)
                removed += 1
            } catch {
                errors.append(error.localizedDescription)
            }
        }
        return (removed, errors)
    }

    @Sendable public static func runningApps(_ bundleNames: [String]) -> [String] {
        guard let result = try? Command.run("/bin/ps", ["-axo", "comm"]) else { return [] }
        let processes = result.output.split(separator: "\n").map { String($0) }
        return bundleNames.filter { name in processes.contains { $0.hasSuffix("/" + name) } }
    }
}
