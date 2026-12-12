import Foundation

/// One item to shred, as seen during the preview.
public struct PlannedEntry: Sendable, Equatable {
    public let entry: WalkEntry
    public let facts: FileFacts?
    /// Set when this item will be left alone, with the reason.
    public let refusal: String?
    /// iCloud placeholder: delete without opening (opening would download it).
    public let deleteOnly: Bool
}

/// One path the user asked to shred, fully previewed: what's inside, where
/// it lives, how it will be shredded and how sure the result will be.
public struct ShredTarget: Sendable {
    public let requestedPath: String
    /// Normalized path; empty when the request itself was refused.
    public let path: String
    public let volume: VolumeInfo?
    public let strategy: Strategy?
    public let entries: [PlannedEntry]
    public let skipped: [SkippedEntry]
    public let copies: [CopyFinding]
    public let copiesChecked: Bool
    /// The whole target is refused.
    public let refusal: String?
    /// Expected assurance if everything goes to plan.
    public let assurance: Assurance
    /// What lowered `assurance` below the strategy's level.
    public let caps: [AssuranceCap]
    public let fileCount: Int
    public let totalBytes: Int64
    /// Bytes one overwrite pass writes (sizes rounded up to whole blocks).
    public let bytesPerPass: Int64

    public var isRefused: Bool { refusal != nil }
}

public struct ShredPlan: Sendable {
    public let targets: [ShredTarget]
    public let options: ShredOptions

    public var actionableTargets: [ShredTarget] { targets.filter { !$0.isRefused } }

    /// Bytes the overwrite passes will write (for progress).
    public var bytesToWrite: Int64 {
        actionableTargets.reduce(0) { sum, target in
            sum + target.bytesPerPass * Int64(target.strategy?.overwritePasses ?? 0)
        }
    }

    public var itemCount: Int {
        actionableTargets.reduce(0) { $0 + $1.entries.count }
    }
}

public struct ShredProgress: Sendable, Equatable {
    public var itemsDone: Int
    public var itemsTotal: Int
    public var bytesDone: Int64
    public var bytesTotal: Int64

    public var fraction: Double {
        let itemPart = itemsTotal > 0 ? Double(itemsDone) / Double(itemsTotal) : 1
        guard bytesTotal > 0 else { return itemPart }
        // Writing dominates the time; items still count so tiny files show movement.
        let bytePart = min(1, Double(bytesDone) / Double(bytesTotal))
        return 0.85 * bytePart + 0.15 * itemPart
    }
}
