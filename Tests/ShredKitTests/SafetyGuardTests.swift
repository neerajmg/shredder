import Darwin
import Foundation
import Testing
@testable import ShredKit

@Suite struct SafetyGuardTests {
    let guard_ = SafetyGuard(homeDirectory: "/Users/tester",
                             protectedTrees: ["/Users/tester/Library/Application Support/Shredder"])

    @Test func refusesSystemLocations() {
        for path in ["/System/Library/Fonts", "/usr/bin/ls", "/bin", "/Library/Preferences/x", "/Applications/Safari.app",
                     "/private/etc/hosts", "/private/var/db/x", "/opt/thing"] {
            #expect(guard_.refusalReason(path) != nil, "should refuse \(path)")
        }
    }

    @Test func refusesHomeAndFoldersMacOSNeeds() {
        for path in ["/Users/tester", "/Users/tester/Desktop", "/Users/tester/Library", "/Users/tester/Documents",
                     "/Users/tester/Library/Keychains/login.keychain-db", "/Users/tester/Library/Mobile Documents",
                     "/Users/tester/.Trash"] {
            #expect(guard_.refusalReason(path) != nil, "should refuse \(path)")
        }
    }

    @Test func refusesOtherUsersAndProtectedTrees() {
        #expect(guard_.refusalReason("/Users/someone/secret.txt") != nil)
        #expect(guard_.refusalReason("/Users/tester/Library/Application Support/Shredder/keys/a.key") != nil)
    }

    @Test func allowsUserItems() {
        for path in ["/Users/tester/Desktop/report.pdf", "/Users/tester/Documents/a/b", "/Users/tester/.Trash/old",
                     "/Users/tester/Library/Caches/com.example", "/Users/Shared/file", "/private/tmp/x",
                     "/Volumes/USB/folder", "/private/var/folders/ab/cdef/T/item"] {
            #expect(guard_.refusalReason(path) == nil, "should allow \(path)")
        }
    }

    @Test func refusesTopLevelsOfTemporaryAndVolumeFolders() {
        #expect(guard_.refusalReason("/private/var/folders/ab") != nil)
        #expect(guard_.refusalReason("/private/var/folders/ab/cdef/T") != nil)
        #expect(guard_.refusalReason("/Volumes") != nil)
    }

    @Test func dataVolumePrefixIsCheckedUnderItsUsualName() {
        #expect(SafetyGuard.stripDataVolumePrefix("/System/Volumes/Data/Users/tester/x") == "/Users/tester/x")
        #expect(SafetyGuard.stripDataVolumePrefix("/System/Library") == "/System/Library")
    }

    @Test func symlinkedParentFoldersAreResolvedBeforeChecking() throws {
        let temp = TempDir()
        // A symlink inside an allowed folder that points into /System.
        symlink("/System", temp.path + "/sneaky")
        let realGuard = UserContext.current().safetyGuard()
        let result = realGuard.check(temp.path + "/sneaky/Library")
        guard case .failure(.refused(let path, _)) = result else {
            Issue.record("expected refusal, got \(result)")
            return
        }
        #expect(path == "/System/Library")
    }

    @Test func aSymlinkItselfIsAllowedAndNotResolved() throws {
        let temp = TempDir()
        symlink("/System", temp.path + "/link")
        let realGuard = UserContext.current().safetyGuard()
        let result = realGuard.check(temp.path + "/link")
        #expect(result == .success(temp.path + "/link"))
    }

    @Test func volumeRootsAreRefused() {
        let realGuard = UserContext.current().safetyGuard()
        #expect(realGuard.isMountRoot("/"))
        #expect(realGuard.check("/").isFailure)
    }
}

extension Result {
    var isFailure: Bool {
        if case .failure = self { return true }
        return false
    }
}
