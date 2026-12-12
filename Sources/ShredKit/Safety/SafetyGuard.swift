import Darwin
import Foundation

/// Decides which paths may be shredded. It works from an allow list: only
/// items inside the user's home folder, on other volumes, or in temporary
/// folders can be shredded, and never the folders macOS itself depends on.
public struct SafetyGuard: Sendable {
    public let homeDirectory: String
    /// Extra paths that must never be shredded, nor anything inside them
    /// (the container key store, the app bundle).
    public let protectedTrees: [String]

    public init(homeDirectory: String, protectedTrees: [String] = []) {
        self.homeDirectory = POSIX.normalize(homeDirectory)
        self.protectedTrees = protectedTrees.map(POSIX.normalize)
    }

    /// Folders in the home directory that may be emptied but not removed.
    static let homeFoldersKeptThemselves = [
        "Desktop", "Documents", "Downloads", "Movies", "Music", "Pictures", "Public",
        "Applications", "Library", ".Trash",
    ]

    /// Inside ~/Library: removing these breaks macOS or sync services.
    static let libraryTreesProtected = ["Keychains"]
    static let libraryFoldersKeptThemselves = [
        "Mobile Documents", "CloudStorage", "Containers", "Group Containers", "Preferences",
        "Application Support", "Caches",
    ]

    /// Checks a path the user asked to shred. Returns the normalized absolute
    /// path (symlinks resolved in parent folders only) or the reason it is refused.
    public func check(_ rawPath: String, currentDirectory: String = FileManager.default.currentDirectoryPath)
        -> Result<String, ShredError> {
        guard !rawPath.isEmpty else {
            return .failure(.invalidArgument("Empty path"))
        }
        let absolute = rawPath.hasPrefix("/") ? rawPath : currentDirectory + "/" + rawPath
        var path = POSIX.resolveParent(absolute)
        path = Self.stripDataVolumePrefix(path)

        guard POSIX.exists(path) else {
            return .failure(.posix(operation: "lstat", path: path, code: ENOENT))
        }
        if let reason = refusalReason(path) {
            return .failure(.refused(path: path, reason: reason))
        }
        return .success(path)
    }

    /// The reason a normalized absolute path is refused, or nil if allowed.
    public func refusalReason(_ path: String) -> String? {
        for tree in protectedTrees where path == tree || path.hasPrefix(tree + "/") {
            return "Protected by Shredder itself (key store or app bundle)"
        }
        if isMountRoot(path) {
            return "This is the top of a volume. Use wipe-free or wipe-drive for whole volumes"
        }

        let home = homeDirectory
        if path == home {
            return "Your home folder itself can't be shredded"
        }
        if path.hasPrefix(home + "/") {
            let relative = String(path.dropFirst(home.count + 1))
            if Self.homeFoldersKeptThemselves.contains(relative) {
                return "macOS needs this folder. Shred what's inside it instead"
            }
            if relative.hasPrefix("Library/") {
                let inLibrary = String(relative.dropFirst("Library/".count))
                for tree in Self.libraryTreesProtected where inLibrary == tree || inLibrary.hasPrefix(tree + "/") {
                    return "Your keychains are protected"
                }
                if Self.libraryFoldersKeptThemselves.contains(inLibrary) {
                    return "macOS needs this folder. Shred what's inside it instead"
                }
            }
            return nil
        }

        // Other volumes: /Volumes/<name>/<something>. The volume root itself is
        // caught by isMountRoot above.
        if path.hasPrefix("/Volumes/") {
            let parts = path.split(separator: "/")
            return parts.count >= 3 ? nil : "Choose items inside the volume, not the volume itself"
        }

        // Temporary folders and the shared folder.
        for root in ["/private/tmp", "/Users/Shared"] where path.hasPrefix(root + "/") {
            return nil
        }
        // Per-user temporary folders: /private/var/folders/xx/yyyy/T/<item>.
        // The levels above the item belong to macOS.
        let tempRoot = "/private/var/folders/"
        if path.hasPrefix(tempRoot) {
            let depth = path.dropFirst(tempRoot.count).split(separator: "/").count
            return depth >= 4 ? nil : "macOS needs this temporary folder. Shred what's inside it instead"
        }

        if path.hasPrefix("/Users/") {
            return "This belongs to another user account"
        }
        return "Outside the folders Shredder may touch (your home folder, other volumes, temporary folders). System locations are never shredded"
    }

    /// True if `path` is where a volume is mounted.
    func isMountRoot(_ path: String) -> Bool {
        var fs = statfs()
        guard statfs(path, &fs) == 0 else { return false }
        let mountPoint = String(fixedCString: fs.f_mntonname)
        // statfs follows a symlink; only a real directory can be a mount root.
        guard let st = try? POSIX.lstat(path), st.isDirectory else { return false }
        return POSIX.normalize(mountPoint) == path
    }

    /// "/System/Volumes/Data/Users/x" names the same item as "/Users/x"
    /// (firmlinks); check it under its usual name.
    static func stripDataVolumePrefix(_ path: String) -> String {
        let prefix = "/System/Volumes/Data"
        if path.hasPrefix(prefix + "/") {
            return String(path.dropFirst(prefix.count))
        }
        return path
    }
}
