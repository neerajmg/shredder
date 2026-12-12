import Foundation

/// How sure the tool is that deleted data can't be recovered.
///
/// - certain: recovery would require breaking AES-256, breaking Apple's
///   hardware encryption, or reassembling destroyed chips.
/// - strong: recovery would need lab-grade work, or your password plus
///   chip-level access to the drive.
/// - weak: leftovers may be recoverable with forensic tools.
public enum AssuranceLevel: Int, Codable, Sendable, Comparable, CaseIterable {
    case weak = 0
    case strong = 1
    case certain = 2

    public static func < (lhs: AssuranceLevel, rhs: AssuranceLevel) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    public var label: String {
        switch self {
        case .weak: return "Weak"
        case .strong: return "Strong"
        case .certain: return "Certain"
        }
    }
}

/// A level plus the reasons behind it. Every level below Certain names what
/// could still leak and what would raise it.
public struct Assurance: Codable, Sendable, Equatable {
    public var level: AssuranceLevel
    /// What the storage itself allows, before copies and problems lower it.
    public var deviceLevel: AssuranceLevel
    /// Why the storage allows `deviceLevel`.
    public var basis: String
    /// What could still allow recovery.
    public var residualRisks: [String]
    /// Actions that would raise the level.
    public var toRaise: [String]

    public init(level: AssuranceLevel, basis: String, residualRisks: [String] = [], toRaise: [String] = []) {
        self.level = level
        self.deviceLevel = level
        self.basis = basis
        self.residualRisks = residualRisks
        self.toRaise = toRaise
    }

    /// Lowers the level to at most `ceiling`, recording why.
    public mutating func cap(at ceiling: AssuranceLevel, risk: String, toRaise action: String? = nil) {
        if level > ceiling { level = ceiling }
        if !residualRisks.contains(risk) { residualRisks.append(risk) }
        if let action, !toRaise.contains(action) { toRaise.append(action) }
    }

    /// Adds a note without changing the level.
    public mutating func note(risk: String) {
        if !residualRisks.contains(risk) { residualRisks.append(risk) }
    }
}

/// One reason to lower (or annotate) an assurance level, kept so the level
/// can be recomputed on a new basis (for example after a free-space wipe).
public struct AssuranceCap: Codable, Sendable, Equatable {
    /// Nil: a note that doesn't lower the level.
    public var level: AssuranceLevel?
    public var risk: String
    public var toRaise: String?

    public init(level: AssuranceLevel?, risk: String, toRaise: String? = nil) {
        self.level = level
        self.risk = risk
        self.toRaise = toRaise
    }
}

extension Assurance {
    public func applying(_ caps: [AssuranceCap]) -> Assurance {
        var result = self
        for cap in caps {
            if let level = cap.level {
                result.cap(at: level, risk: cap.risk, toRaise: cap.toRaise)
            } else {
                result.note(risk: cap.risk)
            }
        }
        return result
    }
}
