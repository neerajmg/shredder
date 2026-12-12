import Darwin
import Foundation
import Testing
@testable import ShredKit

private func identity(_ name: String = "disk9", size: Int64 = 1_000_000_000, serial: String? = "ABC123",
                      isInternal: Bool = false, whole: Bool = true, bus: String = "USB") -> DiskIdentity {
    DiskIdentity(bsdName: name, mediaSize: size, blockSize: 512, model: "Drive", vendor: "Maker", serial: serial,
                 devicePath: "IODeviceTree:/usb@1", busProtocol: bus, isWhole: whole, isInternal: isInternal,
                 isRemovable: false, mediaName: "Drive Media")
}

@Suite struct DiskIdentityTests {
    @Test func anyDifferenceMeansADifferentDrive() {
        let chosen = identity()
        #expect(chosen.isSameDrive(as: identity()))
        #expect(!chosen.isSameDrive(as: identity(size: 2_000_000_000)))
        #expect(!chosen.isSameDrive(as: identity(serial: "XYZ")))
        #expect(!chosen.isSameDrive(as: identity(serial: nil)))
        #expect(!chosen.isSameDrive(as: identity("disk8")))
        var moved = identity()
        moved.devicePath = "IODeviceTree:/usb@2"
        #expect(!chosen.isSameDrive(as: moved))
    }

    @Test func aDriveThatWasReplacedIsNeverWritten() throws {
        // The boot SSD's real identity, but "remembered" with another size:
        // the wipe must stop at the first check, before writing anything.
        guard var remembered = DiskIdentity.capture("disk0") else { return }
        remembered.mediaSize += 4096
        let wiper = DriveWiper(inspector: VolumeInspector())
        #expect(throws: ShredError.self) {
            try wiper.confirmSameDrive(remembered, options: DriveWipeOptions())
        }
    }
}

@Suite struct DriveSafetyTests {
    let inspector = VolumeInspector()
    let user = UserContext.current()

    @Test func refusesInternalPartitionsAndImagesUnlessAllowed() {
        #expect(DriveSafety.refusal(identity: identity(isInternal: true), allowDiskImages: false,
                                    inspector: inspector, user: user) != nil)
        #expect(DriveSafety.refusal(identity: identity(whole: false), allowDiskImages: false,
                                    inspector: inspector, user: user) != nil)
        #expect(DriveSafety.refusal(identity: identity(bus: "Disk Image"), allowDiskImages: false,
                                    inspector: inspector, user: user) != nil)
    }

    @Test func refusesTheStartupDiskEvenIfItLookedExternal() {
        let boot = inspector.bootDisks()
        guard let physical = boot.physical.first else { return }
        #expect(DriveSafety.refusal(identity: identity(physical), allowDiskImages: true,
                                    inspector: inspector, user: user) != nil)
    }

    @Test func allowsAnOrdinaryExternalDrive() {
        #expect(DriveSafety.refusal(identity: identity("disk97"), allowDiskImages: false,
                                    inspector: inspector, user: user) == nil)
    }
}

@Suite struct DriveAssuranceTests {
    @Test func levels() {
        #expect(DriveWiper.assurance(media: .rotational, encryptedSinceFirstUse: false, allEncrypted: false,
                                     isDiskImage: false).level == .strong)
        #expect(DriveWiper.assurance(media: .solidState, encryptedSinceFirstUse: false, allEncrypted: false,
                                     isDiskImage: false).level == .strong)
        #expect(DriveWiper.assurance(media: .solidState, encryptedSinceFirstUse: true, allEncrypted: true,
                                     isDiskImage: false).level == .certain)
        // Saying "encrypted since first use" isn't enough if a volume isn't encrypted.
        #expect(DriveWiper.assurance(media: .solidState, encryptedSinceFirstUse: true, allEncrypted: false,
                                     isDiskImage: false).level == .strong)
        #expect(DriveWiper.assurance(media: .solidState, encryptedSinceFirstUse: true, allEncrypted: true,
                                     isDiskImage: true).level == .weak)
    }

    @Test func flashGetsTwoPassesHardDisksOne() {
        #expect(DriveWiper.defaultPasses(media: .rotational) == 1)
        #expect(DriveWiper.defaultPasses(media: .solidState) == 2)
        #expect(DriveWiper.defaultPasses(media: .unknown) == 2)
    }
}

@Suite struct FreeSpaceWiperTests {
    @Test func neverFillsTheStartupDisk() {
        let boot = VolumeInfo(mountPoint: "/System/Volumes/Data", fsType: "apfs", isInternal: true,
                              isBootContainer: true)
        #expect(FreeSpaceWiper.refusal(for: boot) != nil)
        #expect(FreeSpaceWiper.refusal(for: VolumeInfo(mountPoint: "/Volumes/S", fsType: "smbfs", isNetwork: true)) != nil)
        #expect(FreeSpaceWiper.refusal(for: VolumeInfo(mountPoint: "/Volumes/X", fsType: "exfat")) == nil)
    }

    @Test func levelsAfterWipe() {
        let hdd = VolumeInfo(mountPoint: "/Volumes/H", fsType: "apfs", media: .rotational)
        #expect(FreeSpaceWiper.assurance(after: hdd, declaredRotational: false, journalRelocated: nil).level == .strong)
        let hfs = VolumeInfo(mountPoint: "/Volumes/H", fsType: "hfs", media: .rotational)
        #expect(FreeSpaceWiper.assurance(after: hfs, declaredRotational: false, journalRelocated: false).level == .weak)
        #expect(FreeSpaceWiper.assurance(after: hfs, declaredRotational: false, journalRelocated: true).level == .strong)
        let flash = VolumeInfo(mountPoint: "/Volumes/F", fsType: "exfat", media: .solidState)
        #expect(FreeSpaceWiper.assurance(after: flash, declaredRotational: true, journalRelocated: nil).level == .weak)
    }

    @Test func leftoversFromAnInterruptedRunAreSwept() throws {
        let temp = TempDir()
        _ = temp.file(FreeSpaceWiper.markerPrefix + "abc/00000", text: "fill")
        _ = temp.file("keep.txt", text: "keep")
        #expect(FreeSpaceWiper.sweepLeftovers(mountPoint: temp.path) == 1)
        #expect(try FileManager.default.contentsOfDirectory(atPath: temp.path) == ["keep.txt"])
    }
}

@Suite struct KeystreamSeekTests {
    @Test func seekingMatchesTheStreamAtThatOffset() {
        let stream = Keystream()
        var whole = [UInt8](repeating: 0, count: 1 << 20)
        stream.restarted().fill(&whole, whole.count)
        for offset in [0, 16, 4096, 65_536 + 48, (1 << 20) - 256] {
            var part = [UInt8](repeating: 0, count: 256)
            stream.seeked(to: Int64(offset)).fill(&part, part.count)
            #expect(Array(whole[offset..<offset + 256]) == part, "offset \(offset)")
        }
    }

    @Test func seekingWorksWithAnyNonceAndLargeOffsets() {
        // A nonce of all 0xFF bytes must not leak into the counter half.
        let iv = [UInt8](repeating: 0xFF, count: 8) + [UInt8](repeating: 0, count: 8)
        let stream = Keystream(key: SecureRandom.bytes(32), iv: iv)
        var whole = [UInt8](repeating: 0, count: 4096)
        stream.restarted().fill(&whole, whole.count)
        var tail = [UInt8](repeating: 0, count: 2048)
        stream.seeked(to: 2048).fill(&tail, 2048)
        #expect(Array(whole[2048..<4096]) == tail)
        // An offset of 16 TB seeks without trapping.
        _ = stream.seeked(to: 16 << 40)
    }

    @Test func freshStreamsStartTheirCounterAtZero() {
        #expect(Array(Keystream().iv[8..<16]) == [UInt8](repeating: 0, count: 8))
    }
}

@Suite struct CopyFinderParsingTests {
    @Test func timeMachineSnapshotNamesCarryDates() throws {
        let date = try #require(CopyFinder.timeMachineSnapshotDate("com.apple.TimeMachine.2026-12-11-120000.local"))
        let parts = Calendar.current.dateComponents([.year, .month, .day, .hour], from: date)
        #expect(parts.year == 2026 && parts.month == 12 && parts.day == 11 && parts.hour == 12)
        #expect(CopyFinder.timeMachineSnapshotDate("com.apple.os.update-ABC") == nil)
    }

    @Test func providerNamesHideAccounts() {
        #expect(CopyFinder.providerName("GoogleDrive-someone@example.com") == "Google Drive")
        #expect(CopyFinder.providerName("OneDrive-Personal") == "OneDrive")
        #expect(!CopyFinder.providerName("Dropbox-Work").contains("Work"))
    }

    @Test func theSealedSystemSnapshotIsNeverPurged() {
        #expect(SnapshotPurger.isProtected("com.apple.os.update-5EAEB3CC"))
        #expect(!SnapshotPurger.isProtected("com.apple.TimeMachine.2026-12-11-120000.local"))
    }

    @Test func cloudFoldersAreDetected() {
        let finder = CopyFinder(inspector: VolumeInspector(), homeDirectory: "/Users/tester")
        #expect(finder.cloudFinding(path: "/Users/tester/Library/Mobile Documents/com~apple~CloudDocs/a.txt") != nil)
        #expect(finder.cloudFinding(path: "/Users/tester/Library/CloudStorage/Dropbox/a.txt")?.detail.contains("Dropbox") == true)
    }
}
