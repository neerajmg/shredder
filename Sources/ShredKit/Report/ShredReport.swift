import Foundation

public struct ItemResult: Codable, Sendable, Equatable {
    public enum Outcome: String, Codable, Sendable {
        /// Overwritten (where the strategy calls for it), renamed and deleted.
        case shredded
        /// Renamed and deleted without overwriting (internal SSD, placeholders, links).
        case deleted
        /// Deleted, but the read-back check found a mismatch.
        case verifyFailed
        /// Left alone on purpose (safety rule or changed since preview).
        case skipped
        case failed
    }

    public var path: String
    public var kind: WalkEntry.Kind
    public var outcome: Outcome
    public var bytesOverwritten: Int64
    public var verified: Bool?
    public var message: String?

    public var succeeded: Bool { outcome == .shredded || outcome == .deleted }
}

public struct TargetResult: Codable, Sendable, Equatable {
    public var path: String
    public var volumeSummary: String?
    public var assurance: Assurance
    public var copies: [CopyFinding]
    public var notes: [String]
    public var succeeded: Int
    public var problems: Int
    /// The volume's free space was wiped after shredding.
    public var freeSpaceWiped: Bool
    /// Where the target lived (nil if it was refused before inspection).
    public var volume: VolumeInfo? = nil
    /// A free-space wipe of `volume` would raise the level.
    public var freeSpaceWipeHelps: Bool = false
}

/// The outcome of a shred run. Kept in memory; written out only when the
/// user asks for it, because it contains file names.
public struct ShredReport: Codable, Sendable, Equatable {
    public var targets: [TargetResult]
    public var items: [ItemResult]
    public var wipes: [FreeSpaceWipeReport]
    public var startedAt: Date
    public var finishedAt: Date
    public var cancelled: Bool

    public var succeededCount: Int { items.filter(\.succeeded).count }
    public var problemCount: Int { items.filter { !$0.succeeded }.count }
    public var bytesOverwritten: Int64 { items.reduce(0) { $0 + $1.bytesOverwritten } }

    /// The weakest level across all targets: the honest headline.
    public var overallLevel: AssuranceLevel? {
        targets.map(\.assurance.level).min()
    }
}
