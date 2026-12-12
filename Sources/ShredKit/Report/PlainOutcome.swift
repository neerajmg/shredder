import Foundation

/// One thing left to do after a shred, in plain words, with the action that
/// fixes it (when the app can do that itself).
public struct FixItem: Sendable, Equatable, Identifiable {
    public enum Action: Sendable, Equatable {
        /// Delete snapshots of the volume at `path` (admin rights).
        case purgeSnapshots(path: String, names: [String])
        /// Overwrite the free space of an external volume.
        case wipeFreeSpace(mountPoint: String)
        /// Explain how to delete Time Machine backups.
        case timeMachineHelp
        /// Open the cloud service's website.
        case openCloud(url: String)
        /// Erase a whole external drive.
        case wipeDrive(bsdName: String)
        case none
    }

    /// Also the de-duplication key.
    public var id: String
    public var text: String
    public var buttonTitle: String?
    public var action: Action
}

/// A shred report turned into a headline and a short list of things to fix.
/// Technical levels stay available in the report; this is what people read.
public struct PlainOutcome: Sendable, Equatable {
    public var allGood: Bool
    public var title: String
    public var subtitle: String
    public var fixes: [FixItem]

    public static func from(_ report: ShredReport) -> PlainOutcome {
        var fixes: [FixItem] = []
        func add(_ item: FixItem) {
            if let index = fixes.firstIndex(where: { $0.id == item.id }) {
                // Same fix for several items: merge snapshot names, keep one entry.
                if case .purgeSnapshots(let path, let names) = fixes[index].action,
                   case .purgeSnapshots(_, let more) = item.action {
                    fixes[index].action = .purgeSnapshots(path: path, names: Array(Set(names + more)).sorted())
                }
                return
            }
            fixes.append(item)
        }

        // Items that were left alone or failed, in one line each.
        let skippedTargets = report.targets.filter { $0.volume == nil || ($0.succeeded == 0 && $0.problems > 0) }
        for item in report.items where !item.succeeded {
            let name = POSIX.lastComponent(of: item.path)
            let reason = item.message.map(plainReason) ?? "it couldn't be deleted"
            add(FixItem(id: "item:" + item.path, text: "“\(name)” wasn't deleted: \(reason).", buttonTitle: nil,
                        action: .none))
        }

        for target in report.targets where target.volume != nil && target.succeeded > 0 {
            guard let volume = target.volume else { continue }
            let name = POSIX.lastComponent(of: target.path)
            let drive = volume.volumeName ?? POSIX.lastComponent(of: volume.mountPoint)
            var addedForTarget = false

            for copy in target.copies {
                addedForTarget = true
                switch copy.kind {
                case .localSnapshot:
                    add(FixItem(id: "snapshots:" + volume.mountPoint,
                                text: "A system snapshot on “\(drive)” still holds a copy. Removing it needs your password.",
                                buttonTitle: "Remove Snapshot",
                                action: .purgeSnapshots(path: volume.mountPoint, names: copy.identifiers)))
                case .timeMachine:
                    add(FixItem(id: "timemachine",
                                text: "Copies may still be in your Time Machine backups. Time Machine can't remove single files, only whole backups.",
                                buttonTitle: "How to Fix", action: .timeMachineHelp))
                case .cloud:
                    let provider = copy.identifiers.first ?? "a cloud service"
                    if provider == "iCloud Drive" {
                        add(FixItem(id: "cloud:" + provider,
                                    text: "“\(name)” was in iCloud Drive. iCloud keeps deleted files for 30 days: empty “Recently Deleted” on iCloud.com.",
                                    buttonTitle: "Open iCloud.com",
                                    action: .openCloud(url: "https://www.icloud.com/iclouddrive/")))
                    } else {
                        add(FixItem(id: "cloud:" + provider,
                                    text: "“\(name)” was synced by \(provider), which keeps its own copy. Delete it there too and empty its trash.",
                                    buttonTitle: nil, action: .none))
                    }
                case .clone, .documentVersions:
                    add(FixItem(id: "copy:" + target.path, text: "Another copy of “\(name)” may remain.",
                                buttonTitle: nil, action: .none))
                }
            }

            if target.freeSpaceWipeHelps && !target.freeSpaceWiped && FreeSpaceWiper.refusal(for: volume) == nil {
                addedForTarget = true
                add(FixItem(id: "free:" + volume.mountPoint,
                            text: "Old pieces of deleted files may remain on “\(drive)”. Erasing its leftovers fixes that; on a big drive it can take a while.",
                            buttonTitle: "Erase Leftovers", action: .wipeFreeSpace(mountPoint: volume.mountPoint)))
            }

            if isUnencryptedFlash(volume, target: target), let disk = volume.physicalDisks.first {
                addedForTarget = true
                add(FixItem(id: "flash:" + disk,
                            text: "“\(drive)” is a flash drive (USB stick, card or SSD). On these, single deleted files can't be guaranteed gone; erasing the whole drive is.",
                            buttonTitle: "Erase This Drive…", action: .wipeDrive(bsdName: disk)))
            }

            if target.assurance.level == .weak && !addedForTarget {
                let advice = target.assurance.toRaise.first.map { " \($0)." } ?? ""
                add(FixItem(id: "weak:" + target.path,
                            text: "Traces of “\(name)” may remain: \(lowercasedFirst(target.assurance.basis)).\(advice)",
                            buttonTitle: nil, action: .none))
            }
        }

        let deleted = report.succeededCount
        let levels = report.targets.filter { $0.volume != nil && $0.succeeded > 0 }.map(\.assurance.level)
        let weakest = levels.min()
        let allGood = !report.cancelled && fixes.isEmpty && weakest.map { $0 >= .strong } == true
            && skippedTargets.isEmpty

        let title: String
        let subtitle: String
        if report.cancelled {
            title = "Stopped."
            subtitle = "Some items weren't deleted. You can start again."
        } else if deleted == 0 {
            title = "Nothing was deleted."
            subtitle = "See below for why."
        } else if allGood {
            title = "Done. These files can't be recovered."
            subtitle = weakest == .certain ? "Not even with forensic tools." : "Only a specialised lab could try."
        } else {
            title = "Deleted. A few things need your attention."
            subtitle = "Fix them below to be sure nothing can be recovered."
        }
        return PlainOutcome(allGood: allGood, title: title, subtitle: subtitle, fixes: fixes)
    }

    /// Plain text for an assurance level, for places that show one level.
    public static func sentence(for level: AssuranceLevel) -> String {
        switch level {
        case .certain: return "Can't be recovered, not even with forensic tools."
        case .strong: return "Can't be recovered without a specialised lab."
        case .weak: return "Some traces may remain."
        }
    }

    static func isUnencryptedFlash(_ volume: VolumeInfo, target: TargetResult) -> Bool {
        !volume.isInternal && !volume.isDiskImage && !volume.isNetwork && !volume.isEncrypted
            && (volume.media != .rotational || volume.isSDCard) && target.assurance.deviceLevel == .weak
    }

    static func plainReason(_ message: String) -> String {
        let trimmed = message.hasPrefix("Refused: ") ? String(message.dropFirst(9)) : message
        return lowercasedFirst(trimmed.trimmingCharacters(in: CharacterSet(charactersIn: ". ")))
    }

    static func lowercasedFirst(_ text: String) -> String {
        guard let first = text.first else { return text }
        // Keep words like "APFS" or "FileVault" as they are.
        let second = text.dropFirst().first
        if second.map({ $0.isUppercase }) == true { return text }
        return first.lowercased() + text.dropFirst()
    }
}
