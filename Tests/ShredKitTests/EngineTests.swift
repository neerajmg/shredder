import Darwin
import Foundation
import Testing
@testable import ShredKit

@Suite struct KeystreamTests {
    @Test func sameKeyGivesSameStreamDifferentKeyDiffers() {
        let a = Keystream()
        let b = a.restarted()
        let c = Keystream()
        var x = [UInt8](repeating: 0, count: 4096)
        var y = [UInt8](repeating: 0, count: 4096)
        var z = [UInt8](repeating: 0, count: 4096)
        a.fill(&x, x.count)
        b.fill(&y, y.count)
        c.fill(&z, z.count)
        #expect(x == y)
        #expect(x != z)
        #expect(Set(x).count > 200) // looks random
    }

    @Test func streamContinuesAcrossCalls() {
        let a = Keystream()
        let b = a.restarted()
        var whole = [UInt8](repeating: 0, count: 100)
        var first = [UInt8](repeating: 0, count: 37)
        var second = [UInt8](repeating: 0, count: 63)
        a.fill(&whole, 100)
        b.fill(&first, 37)
        b.fill(&second, 63)
        #expect(whole == first + second)
    }
}

@Suite struct OverwriteEngineTests {
    @Test func overwritesEveryByteAndVerifies() throws {
        let temp = TempDir()
        let marker = Data(String(repeating: "SECRET-MARKER-", count: 50_000).utf8)
        let path = temp.file("victim.bin", contents: marker)
        let fd = open(path, O_RDWR)
        #expect(fd >= 0)
        defer { close(fd) }
        let regions = OverwriteEngine.dataRegions(fd: fd, size: Int64(marker.count), blockSize: 4096, sparse: false)
        #expect(regions == [0..<Int64((marker.count + 4095) / 4096 * 4096)])
        let result = try OverwriteEngine.overwrite(fd: fd, path: path, regions: regions, passes: 2, verify: true)
        #expect(result.verified == true)
        #expect(result.bytesWritten == 2 * regions[0].count)
        let after = try #require(contents(path))
        #expect(after.range(of: Data("SECRET-MARKER".utf8)) == nil)
        #expect(after.count >= marker.count) // slack up to the block boundary was covered too
    }

    @Test func sparseFilesOnlyHaveTheirDataRegionsOverwritten() throws {
        let temp = TempDir()
        let path = temp.path + "/sparse.bin"
        let fd = open(path, O_RDWR | O_CREAT, 0o600)
        defer { close(fd) }
        #expect(ftruncate(fd, 64 << 20) == 0)
        let block = [UInt8](repeating: 0x41, count: 4096)
        #expect(pwrite(fd, block, block.count, 32 << 20) == 4096)
        POSIX.fullSync(fd)
        let regions = OverwriteEngine.dataRegions(fd: fd, size: 64 << 20, blockSize: 4096, sparse: true)
        let total = regions.reduce(0) { $0 + $1.count }
        #expect(total > 0)
        #expect(total < 8 << 20, "only allocated data should be covered, got \(total) bytes")
        #expect(regions.contains { $0.contains(32 << 20) })
    }

    @Test func cancellationStopsMidWrite() throws {
        let temp = TempDir()
        let path = temp.file("big.bin", contents: Data(count: 4 << 20))
        let fd = open(path, O_RDWR)
        defer { close(fd) }
        var calls = 0
        #expect(throws: ShredError.self) {
            _ = try OverwriteEngine.overwrite(fd: fd, path: path, regions: [0..<(4 << 20)], passes: 1, verify: false,
                                              isCancelled: { calls += 1; return calls > 1 })
        }
    }
}

@Suite struct NameScrubberTests {
    @Test func renamesAwayFromOriginalAndShortensAtTheEnd() throws {
        let temp = TempDir()
        let path = temp.file("very-secret-quarterly-report.pdf", text: "x")
        let final = try NameScrubber.scrub(path, passes: 3)
        #expect(!POSIX.exists(path))
        #expect(POSIX.exists(final))
        #expect(POSIX.lastComponent(of: final).count == 8)
        #expect(POSIX.parent(of: final) == temp.path)
        let names = try FileManager.default.contentsOfDirectory(atPath: temp.path)
        #expect(names.count == 1)
    }

    @Test func shortNamesStayTheirLength() throws {
        let temp = TempDir()
        let final = try NameScrubber.scrub(temp.file("ab", text: "x"), passes: 2)
        #expect(POSIX.lastComponent(of: final).count == 2)
    }
}

@Suite struct TreeWalkerTests {
    @Test func seesAppleDoubleFilesThatFoundationHides() throws {
        let temp = TempDir()
        let root = temp.dir("drive")
        _ = temp.file("drive/._photo.jpg", text: "file details")
        _ = temp.file("drive/photo.jpg", text: "photo")
        let names = try TreeWalker.postOrder(root).entries.map { POSIX.lastComponent(of: $0.path) }
        #expect(names.contains("._photo.jpg"))
        // And shredding the folder leaves nothing behind.
        let report = makeShredder().execute(makeShredder().plan(paths: [root]))
        #expect(report.problemCount == 0)
        #expect(!POSIX.exists(root))
    }

    @Test func childrenComeBeforeParentsAndSymlinksAreNotFollowed() throws {
        let temp = TempDir()
        let root = temp.dir("root")
        _ = temp.file("root/a.txt", text: "a")
        _ = temp.file("root/sub/b.txt", text: "b")
        _ = temp.file("root/sub/deeper/c.txt", text: "c")
        let outside = temp.dir("outside")
        _ = temp.file("outside/keep.txt", text: "keep")
        symlink(outside, root + "/link-to-outside")

        let (entries, skipped) = try TreeWalker.postOrder(root)
        #expect(skipped.isEmpty)
        let paths = entries.map(\.path)
        #expect(!paths.contains { $0.hasPrefix(outside) })
        #expect(paths.last == root)
        func index(_ suffix: String) -> Int { paths.firstIndex { $0.hasSuffix(suffix) }! }
        #expect(index("deeper/c.txt") < index("root/sub/deeper"))
        #expect(index("root/sub/deeper") < index("root/sub"))
        #expect(entries.first { $0.path.hasSuffix("link-to-outside") }?.kind == .symlink)
    }
}
