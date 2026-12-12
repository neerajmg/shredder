import Darwin
import Foundation
import Testing
@testable import ShredKit

/// Creates real encrypted disk images, so these tests take a few seconds.
@Suite(.serialized) struct ContainerTests {
    func makeStore(_ home: TempDir) -> ContainerStore {
        ContainerStore(user: UserContext(userName: NSUserName(), homeDirectory: home.path))
    }

    @Test func lifecycleKeepsDataEncryptedAndDestroyMakesItUnopenable() throws {
        let home = TempDir()
        _ = home.dir("Library/Application Support")
        let store = makeStore(home)
        let folder = home.dir("images")

        let record = try store.create(name: "Vault", in: folder, size: 64 << 20)
        #expect(POSIX.exists(record.imagePath))
        #expect(store.find("Vault") == record)
        #expect(store.isExcludedFromBackups())
        let keyStat = try POSIX.lstat(store.keyPath(record.id))
        #expect(keyStat.mode & 0o777 == 0o600)
        #expect(keyStat.size == 32)

        // Write a marker inside, close, and check the image never holds it in plain text.
        let mount = try store.open(record)
        let marker = "CONTAINER-PLAINTEXT-\(UUID().uuidString)"
        FileManager.default.createFile(atPath: mount + "/secret.txt",
                                       contents: Data(String(repeating: marker, count: 2000).utf8))
        // The shredder recognizes the container and rates its contents Strong.
        let plan = FileShredder(options: ShredOptions(), inspector: VolumeInspector(), hardware: .current(),
                                safety: SafetyGuard(homeDirectory: home.path), copyChecker: StubCopyChecker(findings: []),
                                containers: store).plan(paths: [mount + "/secret.txt"])
        #expect(plan.targets.first?.assurance.basis.contains("Shredder container") == true)
        try store.close(record)
        #expect(!store.status(of: record).isOpen)
        #expect(try imageContains(record.imagePath, marker) == false)

        // Reopens with its key.
        _ = try store.open(record)
        try store.close(record)

        let report = try store.destroy(record, purgeSnapshots: false) { path in
            (try? FileManager.default.removeItem(atPath: path)) != nil
        }
        #expect(report.keyDestroyed)
        #expect(report.imageRemoved)
        #expect(!POSIX.exists(store.keyPath(record.id)))
        #expect(store.records().isEmpty)
    }

    @Test func aDestroyedKeyCantOpenACopyOfTheImage() throws {
        let home = TempDir()
        _ = home.dir("Library/Application Support")
        let store = makeStore(home)
        let record = try store.create(name: "Copy", in: home.dir("images"), size: 64 << 20)
        // Someone kept a copy of the image before it was destroyed.
        let copy = home.path + "/stolen.sparsebundle"
        try FileManager.default.copyItem(atPath: record.imagePath, toPath: copy)
        _ = try store.destroy(record, purgeSnapshots: false) { _ in true }
        // Without the key there is nothing to open it with.
        var stolen = record
        stolen.imagePath = copy
        #expect(throws: ShredError.self) { _ = try store.open(stolen) }
    }

    @Test func badNamesAreRejected() throws {
        let home = TempDir()
        _ = home.dir("Library/Application Support")
        let store = makeStore(home)
        for name in ["", "a/b", ".hidden", String(repeating: "x", count: 61)] {
            #expect(throws: ShredError.self) { _ = try store.create(name: name, in: home.path, size: 64 << 20) }
        }
    }

    private func imageContains(_ bundle: String, _ marker: String) throws -> Bool {
        let needle = Data(marker.utf8)
        let walk = try TreeWalker.postOrder(bundle)
        for entry in walk.entries where entry.kind == .file {
            if let data = FileManager.default.contents(atPath: entry.path), data.range(of: needle) != nil {
                return true
            }
        }
        return false
    }
}
