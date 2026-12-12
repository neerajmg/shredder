import Foundation
import Testing
@testable import ShredKit

private func target(_ path: String, level: AssuranceLevel, deviceLevel: AssuranceLevel? = nil,
                    copies: [CopyFinding] = [], volume: VolumeInfo?, wipeHelps: Bool = false) -> TargetResult {
    var assurance = Assurance(level: deviceLevel ?? level, basis: "Basis text")
    if let deviceLevel, deviceLevel != level { assurance.cap(at: level, risk: "r") }
    return TargetResult(path: path, volumeSummary: nil, assurance: assurance, copies: copies, notes: [],
                        succeeded: 1, problems: 0, freeSpaceWiped: false, volume: volume, freeSpaceWipeHelps: wipeHelps)
}

private func report(_ targets: [TargetResult], items: [ItemResult] = []) -> ShredReport {
    let ok = targets.map { ItemResult(path: $0.path, kind: .file, outcome: .deleted, bytesOverwritten: 0, verified: nil, message: nil) }
    return ShredReport(targets: targets, items: ok + items, wipes: [], startedAt: Date(), finishedAt: Date(), cancelled: false)
}

private let internalSSD = VolumeInfo(mountPoint: "/System/Volumes/Data", fsType: "apfs", media: .solidState,
                                     isInternal: true, isEncrypted: true, isFileVault: true, isBootContainer: true)
private let usbStick = VolumeInfo(mountPoint: "/Volumes/STICK", physicalDisks: ["disk6"], fsType: "exfat",
                                  volumeName: "STICK", busProtocol: "USB", media: .solidState)
private let usbHDD = VolumeInfo(mountPoint: "/Volumes/BACKUP", physicalDisks: ["disk7"], fsType: "hfs",
                                volumeName: "BACKUP", busProtocol: "USB", media: .rotational)

@Suite struct PlainOutcomeTests {
    @Test func certainWithoutCopiesIsAllGood() {
        let outcome = PlainOutcome.from(report([target("/Users/x/a.pdf", level: .certain, volume: internalSSD)]))
        #expect(outcome.allGood)
        #expect(outcome.fixes.isEmpty)
        #expect(outcome.title.contains("can't be recovered"))
    }

    @Test func timeMachineAndSnapshotsBecomeFixItemsMergedPerVolume() {
        let tm = CopyFinding(kind: .timeMachine, detail: "tm", remedy: "r")
        let s1 = CopyFinding(kind: .localSnapshot, detail: "s", remedy: "r", toolCanResolve: true, identifiers: ["a"])
        let s2 = CopyFinding(kind: .localSnapshot, detail: "s", remedy: "r", toolCanResolve: true, identifiers: ["b"])
        let outcome = PlainOutcome.from(report([
            target("/Users/x/a.pdf", level: .weak, deviceLevel: .certain, copies: [tm, s1], volume: internalSSD),
            target("/Users/x/b.pdf", level: .weak, deviceLevel: .certain, copies: [tm, s2], volume: internalSSD),
        ]))
        #expect(!outcome.allGood)
        #expect(outcome.fixes.count == 2)
        #expect(outcome.fixes.contains { $0.action == .timeMachineHelp })
        #expect(outcome.fixes.contains { $0.action == .purgeSnapshots(path: "/System/Volumes/Data", names: ["a", "b"]) })
    }

    @Test func flashDrivesOfferAWholeDriveErase() {
        let outcome = PlainOutcome.from(report([target("/Volumes/STICK/a.pdf", level: .weak, volume: usbStick)]))
        #expect(outcome.fixes.map(\.action) == [.wipeDrive(bsdName: "disk6")])
        #expect(!outcome.fixes[0].text.contains("APFS"))
    }

    @Test func hardDisksOfferErasingLeftovers() {
        let outcome = PlainOutcome.from(report([target("/Volumes/BACKUP/a.pdf", level: .weak, volume: usbHDD, wipeHelps: true)]))
        #expect(outcome.fixes.map(\.action) == [.wipeFreeSpace(mountPoint: "/Volumes/BACKUP")])
    }

    @Test func iCloudGetsALinkOtherCloudsANote() {
        let icloud = CopyFinding(kind: .cloud, detail: "d", remedy: "r", identifiers: ["iCloud Drive"])
        let drive = CopyFinding(kind: .cloud, detail: "d", remedy: "r", identifiers: ["Google Drive"])
        let outcome = PlainOutcome.from(report([
            target("/Users/x/a", level: .weak, deviceLevel: .certain, copies: [icloud], volume: internalSSD),
            target("/Users/x/b", level: .weak, deviceLevel: .certain, copies: [drive], volume: internalSSD),
        ]))
        #expect(outcome.fixes.contains { if case .openCloud = $0.action { return true }; return false })
        #expect(outcome.fixes.contains { $0.text.contains("Google Drive") && $0.action == .none })
    }

    @Test func refusedItemsAreExplainedInPlainWords() {
        let refused = TargetResult(path: "/Users/x/Desktop", volumeSummary: nil,
                                   assurance: Assurance(level: .weak, basis: "x"), copies: [], notes: [],
                                   succeeded: 0, problems: 1, freeSpaceWiped: false)
        let item = ItemResult(path: "/Users/x/Desktop", kind: .other, outcome: .skipped, bytesOverwritten: 0,
                              verified: nil, message: "macOS needs this folder. Shred what's inside it instead")
        let outcome = PlainOutcome.from(ShredReport(targets: [refused], items: [item], wipes: [], startedAt: Date(),
                                                    finishedAt: Date(), cancelled: false))
        #expect(outcome.title == "Nothing was deleted.")
        #expect(outcome.fixes.first?.text == "“Desktop” wasn't deleted: macOS needs this folder. Shred what's inside it instead.")
    }

    @Test func searchableNamesSkipShortAndGenericNames() {
        #expect(TraceRegistry.searchableNames(["a.txt", "index.html", "Untitled 3.rtf", "tax-2025.pdf", "TAX-2025.pdf"])
                == ["tax-2025.pdf"])
    }
}
