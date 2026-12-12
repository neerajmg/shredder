import Darwin
import Foundation
@testable import ShredKit

/// A fresh temporary folder (under /private/var/folders/.../T, which the
/// safety guard allows), removed when the test ends.
final class TempDir {
    let path: String

    init() {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("ShredKitTests-\(UUID().uuidString)")
        try! FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX) + 1)
        path = String(cString: realpath(base.path, &buffer)!)
    }

    func file(_ name: String, contents: Data) -> String {
        let p = path + "/" + name
        try! FileManager.default.createDirectory(atPath: POSIX.parent(of: p), withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: p, contents: contents)
        return p
    }

    func file(_ name: String, text: String) -> String {
        file(name, contents: Data(text.utf8))
    }

    func dir(_ name: String) -> String {
        let p = path + "/" + name
        try! FileManager.default.createDirectory(atPath: p, withIntermediateDirectories: true)
        return p
    }

    deinit {
        try? FileManager.default.removeItem(atPath: path)
    }
}

/// Copy checker that reports whatever the test wants.
struct StubCopyChecker: CopyChecking {
    let findings: [CopyFinding]

    func findCopies(path: String, volume: VolumeInfo, earliestBirth: Date) -> [CopyFinding] {
        findings
    }
}

func makeShredder(_ options: ShredOptions = ShredOptions(), findings: [CopyFinding] = [],
                  checkCopies: Bool = true) -> FileShredder {
    FileShredder(options: options, inspector: VolumeInspector(), hardware: .current(),
                 safety: UserContext.current().safetyGuard(),
                 copyChecker: checkCopies ? StubCopyChecker(findings: findings) : nil)
}

func contents(_ path: String) -> Data? {
    FileManager.default.contents(atPath: path)
}
