import Foundation

/// Another copy of the data that survives deleting the original.
public struct CopyFinding: Codable, Sendable, Equatable {
    public enum Kind: String, Codable, Sendable {
        case localSnapshot
        case timeMachine
        case cloud
        case clone
        case documentVersions
    }

    public var kind: Kind
    /// What was found, in plain words.
    public var detail: String
    /// What the user (or the tool, with permission) can do about it.
    public var remedy: String
    /// The tool can resolve it itself (for example, purge local snapshots with admin rights).
    public var toolCanResolve: Bool
    /// Identifiers the resolver needs, such as snapshot names or backup paths.
    public var identifiers: [String]

    public init(kind: Kind, detail: String, remedy: String, toolCanResolve: Bool = false, identifiers: [String] = []) {
        self.kind = kind
        self.detail = detail
        self.remedy = remedy
        self.toolCanResolve = toolCanResolve
        self.identifiers = identifiers
    }
}

/// Looks for copies of a target outside the target itself.
public protocol CopyChecking: Sendable {
    /// - Parameters:
    ///   - path: the normalized target path (file or folder).
    ///   - volume: the volume holding it.
    ///   - earliestBirth: the oldest creation date of anything in the target.
    func findCopies(path: String, volume: VolumeInfo, earliestBirth: Date) -> [CopyFinding]
}
