import Darwin
import Foundation
import Testing
@testable import ShredKit

@Suite struct PrivilegedJobTests {
    let user = UserContext.current()

    @Test func aJobWrittenByItsUserLoads() throws {
        let folder = try JobFolder.create()
        defer { folder.remove() }
        let job = PrivilegedJob(user: user, action: .traces(modules: ["spotlight"], names: [], everything: false))
        try folder.writeJob(job)
        let (loaded, loadedUser) = try folder.loadVerifiedJob()
        #expect(loaded == job)
        #expect(loadedUser.homeDirectory == user.homeDirectory)
        #expect(try POSIX.lstat(folder.path).mode & 0o777 == 0o700)
        #expect(try POSIX.lstat(folder.jobFile).mode & 0o777 == 0o600)
    }

    @Test func aJobClaimingAnotherHomeIsRefused() throws {
        let folder = try JobFolder.create()
        defer { folder.remove() }
        var job = PrivilegedJob(user: user, action: .traces(modules: [], names: [], everything: false))
        job.homeDirectory = "/System"
        try folder.writeJob(job)
        #expect(throws: ShredError.self) { _ = try folder.loadVerifiedJob() }
    }

    @Test func aJobOthersCouldEditIsRefused() throws {
        let folder = try JobFolder.create()
        defer { folder.remove() }
        try folder.writeJob(PrivilegedJob(user: user, action: .traces(modules: [], names: [], everything: false)))
        #expect(chmod(folder.jobFile, 0o666) == 0)
        #expect(throws: ShredError.self) { _ = try folder.loadVerifiedJob() }
    }

    @Test func progressAndResultRoundTrip() throws {
        let folder = try JobFolder.create()
        defer { folder.remove() }
        folder.writeProgress(JobProgress(message: "Overwriting", fraction: 0.5), owner: user)
        #expect(folder.readProgress() == JobProgress(message: "Overwriting", fraction: 0.5))
        try folder.writeResult(JobResult(ok: true, message: "done"), owner: user)
        #expect(folder.readResult()?.ok == true)
        #expect(!folder.isCancelled)
        FileManager.default.createFile(atPath: folder.cancelFile, contents: Data())
        #expect(folder.isCancelled)
    }
}
