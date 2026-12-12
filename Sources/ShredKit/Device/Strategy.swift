import Foundation

public struct ShredOptions: Sendable, Codable, Equatable {
    /// Overwrite passes on media where overwriting reaches the original data.
    public var passes: Int = 1
    /// Overwrite even on the internal SSD, where it is pointless and wears the drive.
    public var forceOverwrite = false
    /// Read the last pass back and compare.
    public var verify = true
    /// The user states that a drive of unknown type is a spinning hard disk.
    public var declaredRotational = false
    /// Shred files that have other hard links (their data disappears under every name).
    public var allowHardlinks = false
    /// Rename passes before deletion, to overwrite the name in directory records.
    public var renamePasses = 3
    /// Remove saved document versions (File > Revert To) before shredding.
    public var removeVersions = true
    /// After shredding, wipe the free space of the volumes involved.
    public var thenWipeFree = false
    public var freeSpace = FreeSpaceWipeOptions()

    public init() {}
}

/// What to do with files on one volume, and the best assurance it can reach
/// before copies elsewhere are taken into account.
public struct Strategy: Codable, Sendable, Equatable {
    public var overwritePasses: Int
    public var verify: Bool
    public var assurance: Assurance
    public var notes: [String]
    /// Running `wipe-free` on this volume afterwards would raise the level.
    public var freeSpaceWipeHelps: Bool
    /// Writing is impossible here (read-only volume).
    public var refusal: String?
    /// Renames before deletion. Only FAT and exFAT rewrite directory entries
    /// in place; on APFS and HFS+ a rename writes new copies of the old name
    /// (copy-on-write metadata, journal), so it is skipped there.
    public var renamePasses: Int = 0

    public var overwrites: Bool { overwritePasses > 0 }
}

public enum StrategyPlanner {
    static let containerAdvice = "Keep future sensitive files in a Shredder container: destroying it is Certain on any drive"
    static let flashWholeDriveAdvice = "Wipe the whole drive, then reformat it as encrypted APFS"
    static let destroyAdvice = "For data already written unencrypted to flash, only physical destruction is 100%"
    static let wipeFreeAdvice = "Run wipe-free on this volume afterwards (or shred with --then-wipe-free); it raises the level to Strong"

    public static func plan(volume: VolumeInfo, hardware: HardwareInfo, options: ShredOptions) -> Strategy {
        var strategy = basePlan(volume: volume, hardware: hardware, options: options)
        strategy.renamePasses = renamePasses(fsType: volume.fsType, requested: options.renamePasses)
        return strategy
    }

    static func renamePasses(fsType: String, requested: Int) -> Int {
        switch fsType {
        case "exfat", "msdos": return requested
        case "apfs", "hfs": return 0
        default: return min(requested, 1)
        }
    }

    private static func basePlan(volume: VolumeInfo, hardware: HardwareInfo, options: ShredOptions) -> Strategy {
        let passes = max(1, options.passes)
        var notes: [String] = []

        if volume.isReadOnly {
            return Strategy(overwritePasses: 0, verify: false,
                            assurance: Assurance(level: .weak, basis: "The volume is read-only"),
                            notes: [], freeSpaceWipeHelps: false,
                            refusal: "The volume is read-only (NTFS drives are read-only on macOS)")
        }

        if volume.isNetwork {
            return Strategy(
                overwritePasses: passes, verify: options.verify,
                assurance: Assurance(
                    level: .weak,
                    basis: "Network share: the server decides where data is stored",
                    residualRisks: ["The server may keep snapshots, backups or a recycle bin"],
                    toRaise: ["Shred the file on the server itself"]),
                notes: [], freeSpaceWipeHelps: false, refusal: nil)
        }

        if volume.isDiskImage {
            var assurance = Assurance(
                level: volume.isEncrypted ? .strong : .weak,
                basis: volume.isEncrypted
                    ? "Encrypted disk image: leftovers inside it are ciphertext"
                    : "Disk image: old data may survive inside the image file or on the drive that stores it",
                toRaise: ["Delete the whole image file", containerAdvice])
            if volume.isEncrypted {
                assurance.note(risk: "Anyone with the image password could read leftovers inside the image")
            }
            return Strategy(overwritePasses: passes, verify: options.verify, assurance: assurance,
                            notes: notes, freeSpaceWipeHelps: !volume.isEncrypted, refusal: nil)
        }

        var media = volume.isSDCard ? .solidState : volume.media
        if media == .unknown && options.declaredRotational {
            media = .rotational
            notes.append("Treated as a spinning hard disk because you said so")
        }

        if volume.isInternal {
            return internalStrategy(volume: volume, media: media, hardware: hardware,
                                    options: options, passes: passes, notes: notes)
        }
        return externalStrategy(volume: volume, media: media, options: options, passes: passes, notes: notes)
    }

    private static func internalStrategy(volume: VolumeInfo, media: MediaKind, hardware: HardwareInfo,
                                         options: ShredOptions, passes: Int, notes: [String]) -> Strategy {
        var notes = notes
        if media == .rotational {
            // Older Macs with an internal hard disk.
            let assurance: Assurance
            if volume.isCopyOnWrite {
                assurance = Assurance(
                    level: volume.isFileVault ? .strong : .weak,
                    basis: "Internal hard disk with APFS: copy-on-write can leave old copies in free space",
                    residualRisks: volume.isFileVault ? ["Leftovers are encrypted by FileVault, but readable with your password"] : [],
                    toRaise: volume.isFileVault ? [] : ["Turn on FileVault"])
            } else {
                assurance = Assurance(
                    level: .strong,
                    basis: "Internal hard disk: overwriting reaches the original sectors",
                    residualRisks: ["Sectors the drive retired as bad keep old data"])
            }
            return Strategy(overwritePasses: passes, verify: options.verify, assurance: assurance,
                            notes: notes, freeSpaceWipeHelps: false, refusal: nil)
        }

        // Internal SSD (or unknown internal storage, treated the same way).
        let overwritePasses = options.forceOverwrite ? passes : 0
        if !options.forceOverwrite {
            notes.append("No overwrite: on an SSD it can't reach the original cells and only wears the drive")
        }
        let assurance: Assurance
        if hardware.hasHardwareStorageEncryption && volume.isFileVault {
            assurance = Assurance(
                level: .certain,
                basis: "Internal SSD with hardware encryption and FileVault: deleted blocks are trimmed and encrypted with keys bound to this Mac, and forensic tools can't carve deleted space")
        } else if hardware.hasHardwareStorageEncryption {
            assurance = Assurance(
                level: .strong,
                basis: "Internal SSD with hardware encryption: deleted space can't be carved",
                residualRisks: ["Without FileVault, anyone who can start up this Mac can read its live files"],
                toRaise: ["Turn on FileVault"])
        } else if volume.isFileVault {
            assurance = Assurance(
                level: .strong,
                basis: "FileVault encrypts leftovers",
                residualRisks: ["On Macs without a T2 or Apple chip, leftovers can be read with your password until the SSD clears them"])
        } else {
            assurance = Assurance(
                level: .weak,
                basis: "Unencrypted internal SSD: leftovers may stay readable until the SSD clears them",
                toRaise: ["Turn on FileVault"])
        }
        return Strategy(overwritePasses: overwritePasses, verify: options.verify && overwritePasses > 0,
                        assurance: assurance, notes: notes, freeSpaceWipeHelps: false, refusal: nil)
    }

    private static func externalStrategy(volume: VolumeInfo, media: MediaKind, options: ShredOptions,
                                         passes: Int, notes: [String]) -> Strategy {
        var notes = notes
        if volume.isEncrypted {
            return Strategy(
                overwritePasses: passes, verify: options.verify,
                assurance: Assurance(
                    level: .strong,
                    basis: "Encrypted volume: leftovers are ciphertext, unreadable without the volume password",
                    residualRisks: ["Someone with the password and chip-level access to the drive could read leftovers"],
                    toRaise: ["Erase the whole drive (crypto-erase) for Certain"]),
                notes: notes, freeSpaceWipeHelps: false, refusal: nil)
        }

        if media == .rotational {
            if volume.isCopyOnWrite {
                return Strategy(
                    overwritePasses: passes, verify: options.verify,
                    assurance: Assurance(
                        level: .weak,
                        basis: "Hard disk with APFS: copy-on-write leaves old copies of data and file names in free space",
                        toRaise: [wipeFreeAdvice]),
                    notes: notes, freeSpaceWipeHelps: true, refusal: nil)
            }
            if volume.fsType == "hfs" {
                return Strategy(
                    overwritePasses: passes, verify: options.verify,
                    assurance: Assurance(
                        level: .weak,
                        basis: "Hard disk with HFS+: overwriting reaches the original sectors, but file names stay in the file system journal",
                        residualRisks: ["Sectors the drive retired as bad keep old data"],
                        toRaise: [wipeFreeAdvice]),
                    notes: notes, freeSpaceWipeHelps: true, refusal: nil)
            }
            return Strategy(
                overwritePasses: passes, verify: options.verify,
                assurance: Assurance(
                    level: .strong,
                    basis: "Hard disk without copy-on-write: overwriting reaches the original sectors",
                    residualRisks: ["Sectors the drive retired as bad keep old data"],
                    toRaise: ["Physical destruction is the only 100% option for a hard disk"]),
                notes: notes, freeSpaceWipeHelps: true, refusal: nil)
        }

        if media == .unknown {
            notes.append("Couldn't tell whether this drive is flash or a spinning disk, so it is treated as flash. If you are sure it is a spinning hard disk, declare it (--declare-hdd)")
        }
        return Strategy(
            overwritePasses: passes, verify: options.verify,
            assurance: Assurance(
                level: .weak,
                basis: "Unencrypted flash: the drive's controller keeps old data in cells software can't reach",
                toRaise: [containerAdvice, flashWholeDriveAdvice, destroyAdvice]),
            notes: notes, freeSpaceWipeHelps: false, refusal: nil)
    }
}
