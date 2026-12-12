import Darwin
import Foundation
import Testing
@testable import ShredKit

@Suite struct FileShredderTests {
    @Test func shredsFoldersFilesAndLinksButNeverLinkTargets() throws {
        let temp = TempDir()
        let root = temp.dir("victim")
        _ = temp.file("victim/a.txt", text: "alpha")
        _ = temp.file("victim/sub/b.txt", text: "beta")
        let keep = temp.file("keep.txt", text: "must survive")
        symlink(keep, root + "/link")

        let shredder = makeShredder()
        let plan = shredder.plan(paths: [root])
        #expect(plan.targets.count == 1)
        #expect(plan.targets[0].refusal == nil)
        let report = shredder.execute(plan)
        #expect(report.problemCount == 0, "\(report.items)")
        #expect(!POSIX.exists(root))
        #expect(contents(keep) == Data("must survive".utf8))
        // Nothing with a random name is left behind next to the target.
        #expect(try FileManager.default.contentsOfDirectory(atPath: temp.path) == ["keep.txt"])
    }

    @Test func previewChangesNothing() throws {
        let temp = TempDir()
        let file = temp.file("draft.txt", text: "draft")
        let plan = makeShredder().plan(paths: [file])
        #expect(plan.itemCount == 1)
        #expect(contents(file) == Data("draft".utf8))
    }

    @Test func hardLinkedFilesAreLeftAloneByDefault() throws {
        let temp = TempDir()
        let file = temp.file("original.txt", text: "shared data")
        #expect(link(file, temp.path + "/other-name.txt") == 0)
        let shredder = makeShredder()
        let plan = shredder.plan(paths: [file])
        #expect(plan.targets[0].entries[0].refusal != nil)
        #expect(plan.targets[0].assurance.level == .weak)
        let report = shredder.execute(plan)
        #expect(report.items[0].outcome == .skipped)
        #expect(contents(file) == Data("shared data".utf8))
        #expect(contents(temp.path + "/other-name.txt") == Data("shared data".utf8))
    }

    @Test func anItemReplacedAfterThePreviewIsNotTouched() throws {
        let temp = TempDir()
        let file = temp.file("doc.txt", text: "old")
        let shredder = makeShredder()
        let plan = shredder.plan(paths: [file])
        // Replace it with a different file under the same name.
        try FileManager.default.removeItem(atPath: file)
        _ = temp.file("doc.txt", text: "new and important")
        let report = shredder.execute(plan)
        #expect(report.items[0].outcome == .skipped)
        #expect(contents(file) == Data("new and important".utf8))
    }

    @Test func forcedOverwriteOnInternalStorageIsVerified() throws {
        let temp = TempDir()
        let file = temp.file("data.bin", contents: Data(repeating: 0x5A, count: 200_000))
        var options = ShredOptions()
        options.forceOverwrite = true
        let shredder = makeShredder(options)
        let report = shredder.execute(shredder.plan(paths: [file]))
        #expect(report.items.count == 1)
        #expect(report.items[0].outcome == .shredded)
        #expect(report.items[0].verified == true)
        #expect(report.items[0].bytesOverwritten >= 200_000)
        #expect(!POSIX.exists(file))
    }

    @Test func copiesFoundElsewhereLowerTheLevel() throws {
        let temp = TempDir()
        let file = temp.file("x.txt", text: "x")
        let finding = CopyFinding(kind: .timeMachine, detail: "backup copy", remedy: "delete backups")
        let plan = makeShredder(findings: [finding]).plan(paths: [file])
        #expect(plan.targets[0].assurance.level == .weak)
        #expect(plan.targets[0].assurance.toRaise.contains("delete backups"))
    }

    @Test func certainIsImpossibleWhenCopiesWerentChecked() throws {
        let temp = TempDir()
        let file = temp.file("x.txt", text: "x")
        let plan = makeShredder(checkCopies: false).plan(paths: [file])
        #expect(plan.targets[0].assurance.level <= .strong)
    }

    @Test func refusedRequestsAreReportedNotShredded() throws {
        let plan = makeShredder().plan(paths: [UserContext.current().homeDirectory, "/System/Library"])
        #expect(plan.targets.allSatisfy { $0.isRefused })
        #expect(plan.itemCount == 0)
    }

    @Test func duplicateAndNestedRequestsAreShreddedOnce() throws {
        let temp = TempDir()
        let root = temp.dir("folder")
        let inner = temp.file("folder/inner.txt", text: "i")
        let plan = makeShredder().plan(paths: [root, inner, root])
        #expect(plan.targets.count == 1)
    }

    @Test func lockedAndReadOnlyFilesAreStillShredded() throws {
        let temp = TempDir()
        let file = temp.file("locked.txt", text: "locked")
        #expect(chmod(file, 0o400) == 0)
        #expect(chflags(file, UInt32(UF_IMMUTABLE)) == 0)
        var options = ShredOptions()
        options.forceOverwrite = true
        let shredder = makeShredder(options)
        let report = shredder.execute(shredder.plan(paths: [file]))
        #expect(report.problemCount == 0, "\(report.items)")
        #expect(!POSIX.exists(file))
    }

    @Test func extendedAttributesAreScrubbed() throws {
        let temp = TempDir()
        let file = temp.file("tagged.txt", text: "t")
        let value = Array("https://example.com/secret-download".utf8)
        #expect(setxattr(file, "com.example.origin", value, value.count, 0, 0) == 0)
        ExtendedAttributes.scrubAll(of: file)
        #expect(ExtendedAttributes.names(of: file).isEmpty)
    }
}
