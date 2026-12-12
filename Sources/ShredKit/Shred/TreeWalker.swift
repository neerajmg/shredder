import Darwin
import Foundation

public struct WalkEntry: Sendable, Equatable {
    public enum Kind: String, Codable, Sendable {
        case file, directory, symlink, other
    }

    public let path: String
    public let kind: Kind
    public let stat: FileStat
}

public struct SkippedEntry: Sendable, Equatable {
    public let path: String
    public let reason: String
}

/// Lists everything under a root, children before their parent (the order
/// in which items can be deleted). It never follows symlinks and never
/// enters another volume mounted inside the tree.
public enum TreeWalker {
    public static func postOrder(_ root: String) throws -> (entries: [WalkEntry], skipped: [SkippedEntry]) {
        let rootStat = try POSIX.lstat(root)
        guard rootStat.isDirectory else {
            return ([WalkEntry(path: root, kind: kind(of: rootStat), stat: rootStat)], [])
        }

        var entries: [WalkEntry] = []
        var skipped: [SkippedEntry] = []
        // Explicit stack instead of recursion: deep trees can't overflow it.
        // Each frame is a directory whose children have been pushed (expanded) or not.
        var stack: [(path: String, stat: FileStat, expanded: Bool)] = [(root, rootStat, false)]
        while var frame = stack.popLast() {
            if frame.expanded {
                entries.append(WalkEntry(path: frame.path, kind: .directory, stat: frame.stat))
                continue
            }
            frame.expanded = true
            stack.append(frame)

            let names: [String]
            do {
                names = try POSIX.listDirectory(frame.path)
            } catch {
                skipped.append(SkippedEntry(path: frame.path, reason: "Can't list folder contents"))
                continue
            }
            for name in names.sorted() {
                let child = frame.path + "/" + name
                guard let st = try? POSIX.lstat(child) else {
                    skipped.append(SkippedEntry(path: child, reason: "Disappeared while listing"))
                    continue
                }
                if st.device != rootStat.device {
                    skipped.append(SkippedEntry(path: child, reason: "Another volume is mounted here; it is left alone"))
                    continue
                }
                if st.isDirectory {
                    stack.append((child, st, false))
                } else {
                    entries.append(WalkEntry(path: child, kind: kind(of: st), stat: st))
                }
            }
        }
        return (entries, skipped)
    }

    static func kind(of st: FileStat) -> WalkEntry.Kind {
        if st.isRegular { return .file }
        if st.isDirectory { return .directory }
        if st.isSymlink { return .symlink }
        return .other
    }
}
