import Darwin
import Foundation

private let needsFDA = "Needs Full Disk Access (System Settings > Privacy & Security > Full Disk Access)"

// MARK: - QuickLook thumbnails

struct QuickLookModule: TraceModule {
    let id = "quicklook"
    let title = "QuickLook thumbnails"
    let explanation = "Finder and QuickLook keep small previews of files you've looked at, even after the files are gone"

    var cacheDirectory: String {
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        let length = confstr(_CS_DARWIN_USER_CACHE_DIR, &buffer, buffer.count)
        let base = length > 0 ? String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
                              : NSTemporaryDirectory()
        return (base as NSString).appendingPathComponent("com.apple.QuickLook.thumbnailcache")
    }

    func scan(_ context: TraceContext) -> TraceResult {
        guard let files = TraceFiles.files(under: cacheDirectory) else { return result(0, "", blocked: needsFDA) }
        let bytes = files.reduce(Int64(0)) { $0 + ((try? POSIX.lstat($1))?.size ?? 0) }
        return result(files.count, "Thumbnail cache: \(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))")
    }

    func clean(_ context: TraceContext) -> TraceResult {
        let before = scan(context).count
        let reset = try? Command.run("/usr/bin/qlmanage", ["-r", "cache"])
        // qlmanage removes the database; shred whatever files remain.
        let leftover = TraceFiles.files(under: cacheDirectory) ?? []
        let shredded = TraceFiles.shred(leftover, context)
        let errors = (reset?.succeeded == false ? ["qlmanage couldn't reset the cache"] : []) + shredded.errors
        return result(before, "Thumbnail cache reset", errors: errors)
    }
}

// MARK: - Recent items

struct RecentItemsModule: TraceModule {
    let id = "recent-items"
    let title = "Recent items"
    let explanation = "Lists of recently opened documents, folders and servers kept by macOS and each app (File > Open Recent)"

    func lists(_ context: TraceContext) -> [String]? {
        let base = context.home + "/Library/Application Support/com.apple.sharedfilelist"
        guard let files = TraceFiles.files(under: base) else { return nil }
        return files.filter { $0.hasSuffix(".sfl3") || $0.hasSuffix(".sfl2") || $0.hasSuffix(".sfl") }
            .filter { !$0.contains("FavoriteItems") && !$0.contains("FavoriteVolumes") && !$0.contains("ProjectsItems") }
    }

    static let finderKeys = ["FXRecentFolders", "GoToField", "GoToFieldHistory", "RecentMoveAndCopyDestinations"]

    func scan(_ context: TraceContext) -> TraceResult {
        guard let files = lists(context) else { return result(0, "", blocked: needsFDA) }
        return result(files.count, "\(files.count) recent-items list(s), plus Finder's recent folders and Go to Folder history")
    }

    func clean(_ context: TraceContext) -> TraceResult {
        guard let files = lists(context) else { return result(0, "", blocked: needsFDA) }
        let shredded = TraceFiles.shred(files, context)
        for key in Self.finderKeys {
            _ = try? Command.run("/usr/bin/defaults", ["delete", "com.apple.finder", key])
        }
        // The service holding these lists in memory would write them back.
        _ = try? Command.run("/usr/bin/killall", ["sharedfilelistd"])
        return result(shredded.removed, "Recent-items lists cleared (sidebar favorites kept)", errors: shredded.errors)
    }
}

// MARK: - Download history (quarantine database)

struct QuarantineModule: TraceModule {
    let id = "quarantine"
    let title = "Download history"
    let explanation = "macOS records every file downloaded from the internet: name, web address and app, kept long after the file is gone"

    func path(_ context: TraceContext) -> String {
        context.home + "/Library/Preferences/com.apple.LaunchServices.QuarantineEventsV2"
    }

    /// With names given, only records mentioning them; otherwise all records.
    func filter(_ context: TraceContext) -> (clause: String?, parameters: [String]) {
        guard !context.everything, !context.names.isEmpty else { return (nil, []) }
        var parts: [String] = []
        var parameters: [String] = []
        for name in context.names {
            let pattern = "%" + SQLiteFile.escapeLike(name) + "%"
            for column in ["LSQuarantineDataURLString", "LSQuarantineOriginURLString"] {
                parts.append("\(column) LIKE ? ESCAPE '\\'")
                parameters.append(pattern)
            }
        }
        return (parts.joined(separator: " OR "), parameters)
    }

    func scan(_ context: TraceContext) -> TraceResult {
        guard POSIX.exists(path(context)) else { return result(0, "No download history") }
        guard let database = SQLiteFile(path(context), readOnly: true) else { return result(0, "", blocked: needsFDA) }
        let (clause, parameters) = filter(context)
        let count = database.count("SELECT COUNT(*) FROM LSQuarantineEvent" + (clause.map { " WHERE \($0)" } ?? ""),
                                   parameters) ?? 0
        return result(count, "\(count) download record(s)")
    }

    func clean(_ context: TraceContext) -> TraceResult {
        guard POSIX.exists(path(context)) else { return result(0, "No download history") }
        guard let database = SQLiteFile(path(context), readOnly: false) else { return result(0, "", blocked: needsFDA) }
        let (clause, parameters) = filter(context)
        let removed = database.secureDelete(table: "LSQuarantineEvent", where: clause, parameters: parameters)
        return result(removed ?? 0, clause == nil ? "Download history erased" : "Matching download records erased",
                      errors: removed == nil ? [database.lastError] : [])
    }
}

// MARK: - Clipboard

struct ClipboardModule: TraceModule {
    let id = "clipboard"
    let title = "Clipboard"
    let explanation = "Whatever was last copied, which may be a file, its name or its contents"

    func scan(_ context: TraceContext) -> TraceResult {
        let has = ((try? Command.run("/usr/bin/pbpaste", []))?.stdout.isEmpty == false)
        return result(has ? 1 : 0, has ? "The clipboard holds something" : "The clipboard is empty")
    }

    func clean(_ context: TraceContext) -> TraceResult {
        let ok = (try? Command.run("/usr/bin/pbcopy", [], stdin: Data()))?.succeeded ?? false
        return result(ok ? 1 : 0, "Clipboard emptied", errors: ok ? [] : ["Couldn't clear the clipboard"])
    }
}

// MARK: - Trash

struct TrashModule: TraceModule {
    let id = "trash"
    let title = "Trash"
    let explanation = "Files moved to the Trash still exist until it is emptied, and emptying it normally only unlinks them"

    func trashes(_ context: TraceContext) -> [String] {
        var result = [context.home + "/.Trash"]
        let uid = getuid() == 0 ? (getpwnam(context.user.userName)?.pointee.pw_uid ?? 0) : getuid()
        for volume in (try? POSIX.listDirectory("/Volumes")) ?? [] {
            result.append("/Volumes/\(volume)/.Trashes/\(uid)")
        }
        return result.filter(POSIX.exists)
    }

    func items(_ context: TraceContext) -> [String]? {
        var all: [String] = []
        for trash in trashes(context) {
            guard let names = try? POSIX.listDirectory(trash) else {
                if trash.hasSuffix("/.Trash") { return nil }
                continue
            }
            all += names.filter { $0 != ".DS_Store" }.map { trash + "/" + $0 }
        }
        return all
    }

    func scan(_ context: TraceContext) -> TraceResult {
        guard let items = items(context) else { return result(0, "", blocked: needsFDA) }
        return result(items.count, "\(items.count) item(s) in the Trash")
    }

    func clean(_ context: TraceContext) -> TraceResult {
        guard let items = items(context) else { return result(0, "", blocked: needsFDA) }
        let shredded = TraceFiles.shred(items, context)
        return result(shredded.removed, "Trash shredded (each item rated by where it lived)", errors: shredded.errors)
    }
}

// MARK: - External drive debris

struct ExternalDebrisModule: TraceModule {
    let id = "external-debris"
    let title = "Mac debris on external drives"
    let explanation = "On external drives macOS leaves ._ files (copies of file details), .DS_Store folder data, a search index and an activity log, all of which can name files you deleted"

    static let rootDebris = [".Spotlight-V100", ".fseventsd", ".Trashes", ".TemporaryItems", ".DocumentRevisions-V100"]

    func volumes(_ context: TraceContext) -> [VolumeInfo] {
        let urls = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: nil, options: [.skipHiddenVolumes]) ?? []
        return urls.compactMap { try? context.inspector.volume(forPath: $0.path) }
            .filter { !$0.isInternal && !$0.isNetwork && !$0.isReadOnly && !$0.isBootContainer }
    }

    func debris(on volume: VolumeInfo) -> [String] {
        var found = Self.rootDebris.map { volume.mountPoint + "/" + $0 }.filter(POSIX.exists)
        guard let walk = try? TreeWalker.postOrder(volume.mountPoint) else { return found }
        for entry in walk.entries {
            let name = POSIX.lastComponent(of: entry.path)
            if Self.rootDebris.contains(where: { entry.path.hasPrefix(volume.mountPoint + "/" + $0) }) { continue }
            if (entry.kind == .file && (name == ".DS_Store" || name.hasPrefix("._"))) { found.append(entry.path) }
        }
        return found
    }

    func scan(_ context: TraceContext) -> TraceResult {
        let all = volumes(context)
        let count = all.reduce(0) { $0 + debris(on: $1).count }
        return result(count, all.isEmpty ? "No external drives connected" : "\(count) item(s) on \(all.count) drive(s)")
    }

    func clean(_ context: TraceContext) -> TraceResult {
        var removed = 0
        var errors: [String] = []
        for volume in volumes(context) {
            let outcome = clean(volume: volume, context)
            removed += outcome.removed
            errors += outcome.errors
        }
        return result(removed, "Debris removed; macOS told not to log or index these drives", errors: errors)
    }

    func clean(volume: VolumeInfo, _ context: TraceContext) -> (removed: Int, errors: [String]) {
        let items = debris(on: volume)
        if items.contains(where: { POSIX.lastComponent(of: $0) == ".Spotlight-V100" }) {
            // Stop indexing first, or Spotlight rebuilds the index right away.
            _ = try? Command.run("/usr/bin/mdutil", ["-i", "off", volume.mountPoint])
        }
        let shredded = TraceFiles.shred(items, context)
        // Ask macOS not to log activity or build a search index here again.
        let log = volume.mountPoint + "/.fseventsd"
        _ = mkdir(log, 0o755)
        FileManager.default.createFile(atPath: log + "/no_log", contents: Data())
        FileManager.default.createFile(atPath: volume.mountPoint + "/.metadata_never_index", contents: Data())
        return shredded
    }
}

// MARK: - Browser history (targeted)

struct BrowserHistoryModule: TraceModule {
    let id = "browser"
    let title = "Browser history and downloads"
    let explanation = "Safari, Chrome and Firefox keep the names and web addresses of files you downloaded"
    let optIn = true
    let targeted = true

    struct Store {
        let browser: String
        let process: String
        let path: String
        /// (table, column) pairs searched for matching text.
        let targets: [(String, String)]
    }

    func stores(_ context: TraceContext) -> [Store] {
        var result: [Store] = [
            Store(browser: "Safari", process: "Safari", path: context.home + "/Library/Safari/History.db",
                  targets: [("history_items", "url"), ("history_visits", "title")]),
        ]
        let chromeRoot = context.home + "/Library/Application Support/Google/Chrome"
        for profile in ((try? POSIX.listDirectory(chromeRoot)) ?? [])
            where profile == "Default" || profile.hasPrefix("Profile ") {
            result.append(Store(browser: "Chrome", process: "Google Chrome", path: "\(chromeRoot)/\(profile)/History",
                                targets: [("downloads", "target_path"), ("downloads_url_chains", "url"), ("urls", "url"),
                                          ("urls", "title")]))
        }
        let firefoxRoot = context.home + "/Library/Application Support/Firefox/Profiles"
        for profile in (try? POSIX.listDirectory(firefoxRoot)) ?? [] {
            result.append(Store(browser: "Firefox", process: "firefox", path: "\(firefoxRoot)/\(profile)/places.sqlite",
                                targets: [("moz_annos", "content"), ("moz_places", "url"), ("moz_places", "title")]))
        }
        return result.filter { POSIX.exists($0.path) }
    }

    func scan(_ context: TraceContext) -> TraceResult { run(context, delete: false) }
    func clean(_ context: TraceContext) -> TraceResult { run(context, delete: true) }

    private func run(_ context: TraceContext, delete: Bool) -> TraceResult {
        guard context.everything || !context.names.isEmpty else {
            return result(0, "", blocked: "Name the files to look for (--name), or use --everything")
        }
        var total = 0
        var errors: [String] = []
        var blocked: String?
        for store in stores(context) {
            if delete, !context.runningApps([store.process]).isEmpty {
                errors.append("\(store.browser) is open; quit it and run again")
                continue
            }
            guard let database = SQLiteFile(store.path, readOnly: !delete) else {
                blocked = needsFDA
                continue
            }
            for (table, column) in store.targets {
                let (clause, parameters) = whereClause(column: column, context: context)
                if delete {
                    total += database.secureDelete(table: table, where: clause, parameters: parameters) ?? 0
                } else {
                    total += database.count("SELECT COUNT(*) FROM \(table) WHERE \(clause)", parameters) ?? 0
                }
            }
        }
        return result(total, delete ? "Matching history entries erased" : "\(total) matching history entr(ies)",
                      blocked: total == 0 ? blocked : nil, errors: errors)
    }

    func whereClause(column: String, context: TraceContext) -> (String, [String]) {
        if context.everything { return ("1", []) }
        let parts = context.names.map { _ in "\(column) LIKE ? ESCAPE '\\'" }
        let parameters = context.names.map { "%" + SQLiteFile.escapeLike($0) + "%" }
        return (parts.joined(separator: " OR "), parameters)
    }
}

// MARK: - Shell history (targeted)

struct ShellHistoryModule: TraceModule {
    let id = "shell-history"
    let title = "Terminal command history"
    let explanation = "zsh and bash save commands you typed, including file names"
    let optIn = true
    let targeted = true

    func files(_ context: TraceContext) -> [String] {
        var result = [context.home + "/.zsh_history", context.home + "/.bash_history"]
        let sessions = context.home + "/.zsh_sessions"
        result += ((try? POSIX.listDirectory(sessions)) ?? []).map { sessions + "/" + $0 }
        return result.filter(POSIX.exists)
    }

    func matchingLines(_ path: String, _ context: TraceContext) -> (keep: [Substring], drop: Int)? {
        guard let data = FileManager.default.contents(atPath: path) else { return nil }
        // History files may contain bytes that aren't valid UTF-8; keep them as-is.
        let text = String(decoding: data, as: UTF8.self)
        var keep: [Substring] = []
        var drop = 0
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            if context.matches(String(line)) { drop += 1 } else { keep.append(line) }
        }
        return (keep, drop)
    }

    func scan(_ context: TraceContext) -> TraceResult {
        guard context.everything || !context.names.isEmpty else {
            return result(0, "", blocked: "Name the files to look for (--name), or use --everything")
        }
        let count = files(context).reduce(0) { $0 + (matchingLines($1, context)?.drop ?? 0) }
        return result(count, "\(count) matching line(s)")
    }

    func clean(_ context: TraceContext) -> TraceResult {
        guard context.everything || !context.names.isEmpty else {
            return result(0, "", blocked: "Name the files to look for (--name), or use --everything")
        }
        var removed = 0
        var errors: [String] = []
        for path in files(context) {
            guard let (keep, drop) = matchingLines(path, context), drop > 0 else { continue }
            let text = keep.joined(separator: "\n")
            // Rewrite in place so the file keeps its owner and permissions.
            if let handle = FileHandle(forUpdatingAtPath: path) {
                handle.truncateFile(atOffset: 0)
                handle.write(Data(text.utf8))
                try? handle.synchronize()
                try? handle.close()
                removed += drop
            } else {
                errors.append("Couldn't rewrite \(POSIX.lastComponent(of: path))")
            }
        }
        return result(removed, "Lines removed. Open Terminal windows keep their own history and write it back when closed: close them first", errors: errors)
    }
}

// MARK: - Autosave (opt-in: may hold unsaved work)

struct AutosaveModule: TraceModule {
    let id = "autosave"
    let title = "Autosaved document copies"
    let explanation = "Apps keep autosaved copies of open or unsaved documents. Removing them discards unsaved work"
    let optIn = true

    func folders(_ context: TraceContext) -> [String] {
        var result = [context.home + "/Library/Autosave Information"]
        let containers = context.home + "/Library/Containers"
        for app in (try? POSIX.listDirectory(containers)) ?? [] {
            result.append("\(containers)/\(app)/Data/Library/Autosave Information")
        }
        return result.filter(POSIX.exists)
    }

    func items(_ context: TraceContext) -> [String] {
        folders(context).flatMap { folder in
            ((try? POSIX.listDirectory(folder)) ?? [])
                .filter { $0 != ".DS_Store" }.map { folder + "/" + $0 }
        }
    }

    func scan(_ context: TraceContext) -> TraceResult {
        let found = items(context)
        return result(found.count, "\(found.count) autosaved item(s)")
    }

    func clean(_ context: TraceContext) -> TraceResult {
        let shredded = TraceFiles.shred(items(context), context)
        return result(shredded.removed, "Autosaved copies shredded", errors: shredded.errors)
    }
}

// MARK: - Admin-only system modules

struct FSEventsModule: TraceModule {
    let id = "fsevents"
    let title = "File activity log (this Mac)"
    let explanation = "macOS logs the paths of files created, renamed and deleted. Clearing it makes Time Machine and Spotlight do one slower, full scan"
    let optIn = true
    let needsAdmin = true
    let directory = "/System/Volumes/Data/.fseventsd"

    func logs() -> [String] {
        ((try? POSIX.listDirectory(directory)) ?? [])
            .filter { $0 != "fseventsd-uuid" && $0 != "no_log" }
            .map { directory + "/" + $0 }
    }

    func scan(_ context: TraceContext) -> TraceResult {
        if let blocked = adminBlocked() { return blocked }
        let found = logs()
        return result(found.count, "\(found.count) log file(s)")
    }

    func clean(_ context: TraceContext) -> TraceResult {
        if let blocked = adminBlocked() { return blocked }
        var removed = 0
        for path in logs() where unlink(path) == 0 { removed += 1 }
        POSIX.syncDirectory(directory)
        return result(removed, "Activity log cleared")
    }
}

struct SpotlightModule: TraceModule {
    let id = "spotlight"
    let title = "Spotlight index (this Mac)"
    let explanation = "The search index holds file names and words from file contents. Rebuilding replaces it; search is slower for a while"
    let optIn = true
    let needsAdmin = true

    func scan(_ context: TraceContext) -> TraceResult {
        adminBlocked() ?? result(1, "Can be rebuilt")
    }

    func clean(_ context: TraceContext) -> TraceResult {
        if let blocked = adminBlocked() { return blocked }
        let erase = try? Command.run("/usr/bin/mdutil", ["-E", "/"])
        return result(erase?.succeeded == true ? 1 : 0, "Spotlight index erased; it rebuilds in the background",
                      errors: erase?.succeeded == true ? [] : ["mdutil failed"])
    }
}

struct SystemLogModule: TraceModule {
    let id = "system-log"
    let title = "System log"
    let explanation = "The unified system log can mention file names. Erasing it removes all logs, which also hampers troubleshooting"
    let optIn = true
    let needsAdmin = true

    func scan(_ context: TraceContext) -> TraceResult {
        adminBlocked() ?? result(1, "Can be erased")
    }

    func clean(_ context: TraceContext) -> TraceResult {
        if let blocked = adminBlocked() { return blocked }
        let erase = try? Command.run("/usr/bin/log", ["erase", "--all"])
        return result(erase?.succeeded == true ? 1 : 0, "System log erased",
                      errors: erase?.succeeded == true ? [] : ["log erase failed"])
    }
}
