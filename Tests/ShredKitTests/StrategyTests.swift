import Foundation
import Testing
@testable import ShredKit

private let appleSilicon = HardwareInfo(chip: .appleSilicon)
private let intelT2 = HardwareInfo(chip: .intelT2)
private let intel = HardwareInfo(chip: .intel)

private func internalSSD(fileVault: Bool) -> VolumeInfo {
    VolumeInfo(mountPoint: "/System/Volumes/Data", fsType: "apfs", busProtocol: "Apple Fabric",
               media: .solidState, isInternal: true, isEncrypted: fileVault, isFileVault: fileVault,
               isBootContainer: true)
}

private func external(_ fs: String, media: MediaKind, encrypted: Bool = false, bus: String = "USB") -> VolumeInfo {
    VolumeInfo(mountPoint: "/Volumes/X", fsType: fs, busProtocol: bus, media: media, isEncrypted: encrypted)
}

@Suite struct StrategyTests {
    @Test func internalSSDWithHardwareEncryptionAndFileVaultIsCertainWithoutOverwrite() {
        for hardware in [appleSilicon, intelT2] {
            let s = StrategyPlanner.plan(volume: internalSSD(fileVault: true), hardware: hardware, options: ShredOptions())
            #expect(s.assurance.level == .certain)
            #expect(s.overwritePasses == 0)
            #expect(s.refusal == nil)
        }
    }

    @Test func forceOverwriteOverwritesOnInternalSSD() {
        var options = ShredOptions()
        options.forceOverwrite = true
        options.passes = 3
        let s = StrategyPlanner.plan(volume: internalSSD(fileVault: true), hardware: appleSilicon, options: options)
        #expect(s.overwritePasses == 3)
        #expect(s.assurance.level == .certain)
    }

    @Test func internalSSDWithoutHardwareEncryptionIsNeverCertain() {
        let withFileVault = StrategyPlanner.plan(volume: internalSSD(fileVault: true), hardware: intel, options: ShredOptions())
        #expect(withFileVault.assurance.level == .strong)
        let without = StrategyPlanner.plan(volume: internalSSD(fileVault: false), hardware: intel, options: ShredOptions())
        #expect(without.assurance.level == .weak)
        #expect(without.assurance.toRaise.contains("Turn on FileVault"))
    }

    @Test func appleSiliconWithoutFileVaultIsStrong() {
        let s = StrategyPlanner.plan(volume: internalSSD(fileVault: false), hardware: appleSilicon, options: ShredOptions())
        #expect(s.assurance.level == .strong)
    }

    @Test func externalHardDiskWithHFSKeepsNamesInJournalUntilWipeFree() {
        let s = StrategyPlanner.plan(volume: external("hfs", media: .rotational), hardware: appleSilicon, options: ShredOptions())
        #expect(s.assurance.level == .weak)
        #expect(s.freeSpaceWipeHelps)
        #expect(s.renamePasses == 0)
    }

    @Test func renamesOnlyWhereTheyOverwriteInPlace() {
        #expect(StrategyPlanner.renamePasses(fsType: "exfat", requested: 3) == 3)
        #expect(StrategyPlanner.renamePasses(fsType: "msdos", requested: 3) == 3)
        #expect(StrategyPlanner.renamePasses(fsType: "apfs", requested: 3) == 0)
        #expect(StrategyPlanner.renamePasses(fsType: "hfs", requested: 3) == 0)
    }

    @Test func externalHardDiskWithoutCopyOnWriteIsStrongAndOverwrites() {
        for fs in ["exfat", "msdos"] {
            let s = StrategyPlanner.plan(volume: external(fs, media: .rotational), hardware: appleSilicon, options: ShredOptions())
            #expect(s.assurance.level == .strong, "fs \(fs)")
            #expect(s.overwritePasses == 1)
            #expect(s.verify)
        }
    }

    @Test func externalHardDiskWithAPFSNeedsFreeSpaceWipe() {
        let s = StrategyPlanner.plan(volume: external("apfs", media: .rotational), hardware: appleSilicon, options: ShredOptions())
        #expect(s.assurance.level == .weak)
        #expect(s.freeSpaceWipeHelps)
    }

    @Test func unencryptedExternalFlashIsWeakAndSaysWhatWouldHelp() {
        let s = StrategyPlanner.plan(volume: external("exfat", media: .solidState), hardware: appleSilicon, options: ShredOptions())
        #expect(s.assurance.level == .weak)
        #expect(s.overwritePasses == 1)
        #expect(s.assurance.toRaise.contains(StrategyPlanner.containerAdvice))
        #expect(s.assurance.toRaise.contains(StrategyPlanner.destroyAdvice))
    }

    @Test func unknownMediaIsTreatedAsFlashUnlessDeclared() {
        let unknown = StrategyPlanner.plan(volume: external("exfat", media: .unknown), hardware: appleSilicon, options: ShredOptions())
        #expect(unknown.assurance.level == .weak)
        #expect(unknown.notes.contains { $0.contains("--declare-hdd") })

        var options = ShredOptions()
        options.declaredRotational = true
        let declared = StrategyPlanner.plan(volume: external("exfat", media: .unknown), hardware: appleSilicon, options: options)
        #expect(declared.assurance.level == .strong)
    }

    @Test func declaringHDDNeverOverridesKnownFlash() {
        var options = ShredOptions()
        options.declaredRotational = true
        let s = StrategyPlanner.plan(volume: external("exfat", media: .solidState), hardware: appleSilicon, options: options)
        #expect(s.assurance.level == .weak)
    }

    @Test func sdCardIsFlashEvenIfReaderSaysNothing() {
        let card = external("msdos", media: .unknown, bus: "Secure Digital")
        var options = ShredOptions()
        options.declaredRotational = true
        let s = StrategyPlanner.plan(volume: card, hardware: appleSilicon, options: options)
        #expect(s.assurance.level == .weak)
    }

    @Test func encryptedExternalVolumeIsStrong() {
        let s = StrategyPlanner.plan(volume: external("apfs", media: .solidState, encrypted: true), hardware: appleSilicon, options: ShredOptions())
        #expect(s.assurance.level == .strong)
    }

    @Test func readOnlyVolumeIsRefused() {
        var volume = external("ntfs", media: .rotational)
        volume.isReadOnly = true
        let s = StrategyPlanner.plan(volume: volume, hardware: appleSilicon, options: ShredOptions())
        #expect(s.refusal != nil)
    }

    @Test func networkSharesAndDiskImagesAreNeverStrongUnlessEncrypted() {
        let network = VolumeInfo(mountPoint: "/Volumes/Share", fsType: "smbfs", isNetwork: true)
        #expect(StrategyPlanner.plan(volume: network, hardware: appleSilicon, options: ShredOptions()).assurance.level == .weak)

        var image = VolumeInfo(mountPoint: "/Volumes/Img", fsType: "apfs", busProtocol: "Disk Image", isDiskImage: true)
        #expect(StrategyPlanner.plan(volume: image, hardware: appleSilicon, options: ShredOptions()).assurance.level == .weak)
        image.isEncrypted = true
        #expect(StrategyPlanner.plan(volume: image, hardware: appleSilicon, options: ShredOptions()).assurance.level == .strong)
    }
}

@Suite struct AssuranceTests {
    @Test func capOnlyLowersAndRecordsWhy() {
        var a = Assurance(level: .certain, basis: "base")
        a.cap(at: .strong, risk: "r1", toRaise: "fix1")
        #expect(a.level == .strong)
        #expect(a.deviceLevel == .certain)
        a.cap(at: .certain, risk: "r2")
        #expect(a.level == .strong)
        a.cap(at: .weak, risk: "r1", toRaise: "fix1")
        #expect(a.level == .weak)
        #expect(a.residualRisks == ["r1", "r2"])
        #expect(a.toRaise == ["fix1"])
    }
}

@Suite struct VolumeClassificationTests {
    private func classify(_ d: [String: Any]) -> VolumeInfo {
        VolumeInspector.volumeInfo(fromDiskutil: d, mountPoint: "/Volumes/X", fsType: "exfat", readOnly: false,
                                   blockSize: 4096, bootContainer: "disk3")
    }

    @Test func removableMediaIsFlashEvenIfItClaimsRotational() {
        let v = classify(["SolidState": false, "RemovableMedia": true, "BusProtocol": "USB"])
        #expect(v.media == .solidState)
    }

    @Test func fixedNonSolidStateIsRotational() {
        #expect(classify(["SolidState": false, "RemovableMedia": false]).media == .rotational)
    }

    @Test func missingMediumTypeIsUnknown() {
        #expect(classify(["BusProtocol": "USB"]).media == .unknown)
    }

    @Test func apfsPhysicalStoresMapToWholeDisks() {
        let v = classify(["APFSPhysicalStores": [["APFSPhysicalStore": "disk0s2"]], "APFSContainerReference": "disk3",
                          "Internal": true, "FileVault": true])
        #expect(v.physicalDisks == ["disk0"])
        #expect(v.isBootContainer)
        #expect(v.isEncrypted)
        #expect(v.isInternal)
    }

    @Test func wholeDiskParsing() {
        #expect(VolumeInspector.wholeDisk("disk10s3") == "disk10")
        #expect(VolumeInspector.wholeDisk("disk4") == "disk4")
    }

    @Test func diskImageDetection() {
        #expect(classify(["BusProtocol": "Disk Image"]).isDiskImage)
    }
}
