import Darwin
import Foundation
import SQLite3
import Testing
@testable import ShredKit

private func context(_ home: TempDir, names: [String] = [], everything: Bool = false) -> TraceContext {
    TraceContext(user: UserContext(userName: NSUserName(), homeDirectory: home.path), names: names,
                 everything: everything, shredder: nil, inspector: VolumeInspector(), runningApps: { _ in [] })
}

private func makeDatabase(_ path: String, _ sql: [String]) {
    var db: OpaquePointer?
    #expect(sqlite3_open(path, &db) == SQLITE_OK)
    for statement in sql { #expect(sqlite3_exec(db, statement, nil, nil, nil) == SQLITE_OK, "\(statement)") }
    sqlite3_close(db)
}

private func fileContains(_ path: String, _ text: String) -> Bool {
    for candidate in [path, path + "-wal", path + "-journal"] {
        if let data = FileManager.default.contents(atPath: candidate), data.range(of: Data(text.utf8)) != nil {
            return true
        }
    }
    return false
}

@Suite struct TraceTests {
    @Test func shellHistoryLosesOnlyMatchingLines() throws {
        let home = TempDir()
        let history = home.file(".zsh_history", text: "ls\nopen ~/Secret-Plan.pdf\ncd /tmp\nrm secret-plan.pdf\n")
        #expect(chmod(history, 0o600) == 0)
        let module = ShellHistoryModule()
        #expect(module.scan(context(home)).blocked != nil) // needs a name
        #expect(module.scan(context(home, names: ["secret-plan.pdf"])).count == 2)
        let cleaned = module.clean(context(home, names: ["secret-plan.pdf"]))
        #expect(cleaned.count == 2)
        let text = String(decoding: try #require(contents(history)), as: UTF8.self)
        #expect(!text.localizedCaseInsensitiveContains("secret-plan"))
        #expect(text.contains("cd /tmp"))
        #expect(try POSIX.lstat(history).mode & 0o777 == 0o600)
    }

    @Test func downloadHistoryIsErasedFromTheDatabaseFileItself() throws {
        let home = TempDir()
        _ = home.dir("Library/Preferences")
        let marker = "https://example.com/very-secret-download-\(UUID().uuidString).zip"
        let path = home.path + "/Library/Preferences/com.apple.LaunchServices.QuarantineEventsV2"
        makeDatabase(path, [
            "CREATE TABLE LSQuarantineEvent (LSQuarantineEventIdentifier TEXT, LSQuarantineDataURLString TEXT)",
            "INSERT INTO LSQuarantineEvent VALUES ('a', '\(marker)')",
            "INSERT INTO LSQuarantineEvent VALUES ('b', 'https://example.com/other.zip')",
        ])
        #expect(fileContains(path, marker))
        let module = QuarantineModule()
        #expect(module.scan(context(home)).count == 2)
        #expect(module.clean(context(home)).count == 2)
        #expect(module.scan(context(home)).count == 0)
        #expect(!fileContains(path, marker), "deleted rows must not linger in free pages")
    }

    @Test func downloadHistoryCanBeCleanedForNamedFilesOnly() throws {
        let home = TempDir()
        _ = home.dir("Library/Preferences")
        let path = home.path + "/Library/Preferences/com.apple.LaunchServices.QuarantineEventsV2"
        makeDatabase(path, [
            "CREATE TABLE LSQuarantineEvent (LSQuarantineDataURLString TEXT, LSQuarantineOriginURLString TEXT)",
            "INSERT INTO LSQuarantineEvent VALUES ('https://x.example/tax-return-2025.pdf', 'https://x.example')",
            "INSERT INTO LSQuarantineEvent VALUES ('https://y.example/holiday.jpg', 'https://y.example')",
        ])
        let module = QuarantineModule()
        #expect(module.clean(context(home, names: ["tax-return-2025.pdf"])).count == 1)
        #expect(module.scan(context(home)).count == 1)
        #expect(!fileContains(path, "tax-return-2025"))
        #expect(fileContains(path, "holiday.jpg"))
    }

    @Test func browserMatchingUsesOnlyNamedFiles() throws {
        let home = TempDir()
        let profile = home.dir("Library/Application Support/Google/Chrome/Default")
        let path = profile + "/History"
        makeDatabase(path, [
            "CREATE TABLE downloads (target_path TEXT)",
            "CREATE TABLE downloads_url_chains (url TEXT)",
            "CREATE TABLE urls (url TEXT, title TEXT)",
            "INSERT INTO downloads VALUES ('/Users/x/Downloads/tax_100%_secret.pdf')",
            "INSERT INTO downloads VALUES ('/Users/x/Downloads/holiday.jpg')",
            "INSERT INTO urls VALUES ('https://a.example/tax_100%_secret.pdf', 'tax')",
        ])
        let module = BrowserHistoryModule()
        // Wildcards in the name are literal: "%" must not match everything.
        #expect(module.scan(context(home, names: ["tax_100%_secret.pdf"])).count == 2)
        #expect(module.scan(context(home, names: ["100%"])).count == 2)
        #expect(module.scan(context(home, names: ["%"])).count == 2)
        _ = module.clean(context(home, names: ["tax_100%_secret.pdf"]))
        #expect(module.scan(context(home, names: ["tax_100%_secret.pdf"])).count == 0)
        #expect(module.scan(context(home, names: ["holiday"])).count == 1)
        #expect(!fileContains(path, "tax_100%_secret"))
    }

    @Test func externalDebrisIsRemovedAndLoggingTurnedOff() throws {
        let volume = TempDir()
        _ = volume.file("._photo.jpg", text: "appledouble")
        _ = volume.file("folder/.DS_Store", text: "dsstore")
        _ = volume.file(".Spotlight-V100/index", text: "index")
        _ = volume.file("folder/keep.txt", text: "keep")
        let info = VolumeInfo(mountPoint: volume.path, fsType: "exfat")
        let module = ExternalDebrisModule()
        #expect(module.debris(on: info).count == 3)
        let outcome = module.clean(volume: info, context(volume))
        #expect(outcome.errors.isEmpty)
        #expect(module.debris(on: info).filter { !$0.hasSuffix(".fseventsd") }.isEmpty)
        #expect(POSIX.exists(volume.path + "/.fseventsd/no_log"))
        #expect(POSIX.exists(volume.path + "/.metadata_never_index"))
        #expect(contents(volume.path + "/folder/keep.txt") == Data("keep".utf8))
    }

    @Test func browsersThatAreOpenAreNotEdited() throws {
        let home = TempDir()
        let profile = home.dir("Library/Application Support/Google/Chrome/Default")
        makeDatabase(profile + "/History", ["CREATE TABLE downloads (target_path TEXT)",
                                            "INSERT INTO downloads VALUES ('secret.pdf')"])
        let open = TraceContext(user: UserContext(userName: NSUserName(), homeDirectory: home.path), names: ["secret"],
                                everything: false, shredder: nil, inspector: VolumeInspector(),
                                runningApps: { $0 })
        let result = BrowserHistoryModule().clean(open)
        #expect(!result.errors.isEmpty)
        #expect(BrowserHistoryModule().scan(context(home, names: ["secret"])).count == 1)
    }

    @Test func everyModuleHasAnIdTitleAndExplanation() {
        #expect(Set(TraceRegistry.all.map(\.id)).count == TraceRegistry.all.count)
        for module in TraceRegistry.all {
            #expect(!module.title.isEmpty && !module.explanation.isEmpty)
        }
        // Modules that destroy unsaved work or system state never run by default.
        for id in ["autosave", "fsevents", "spotlight", "system-log", "browser", "shell-history"] {
            #expect(TraceRegistry.defaults.allSatisfy { $0.id != id })
        }
    }
}
