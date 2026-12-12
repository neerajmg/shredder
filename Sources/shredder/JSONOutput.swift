import Foundation
import ShredKit

enum JSONOutput {
    static func print<T: Encodable>(_ value: T) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(value)
        FileHandle.standardOutput.write(data)
        FileHandle.standardOutput.write(Data("\n".utf8))
    }
}

/// Codable view of a preview, for --json.
struct PlanSummary: Encodable {
    struct Target: Encodable {
        let requestedPath: String
        let path: String
        let refusal: String?
        let volume: VolumeInfo?
        let strategy: Strategy?
        let assurance: Assurance
        let copies: [CopyFinding]
        let copiesChecked: Bool
        let fileCount: Int
        let totalBytes: Int64
        let leftAlone: [String: String]
        let skippedInside: Int
    }

    let targets: [Target]
    let expectedLevel: AssuranceLevel?

    init(_ plan: ShredPlan) {
        targets = plan.targets.map { target in
            var leftAlone: [String: String] = [:]
            for entry in target.entries {
                if let refusal = entry.refusal { leftAlone[entry.entry.path] = refusal }
            }
            return Target(requestedPath: target.requestedPath, path: target.path, refusal: target.refusal,
                          volume: target.volume, strategy: target.strategy, assurance: target.assurance,
                          copies: target.copies, copiesChecked: target.copiesChecked,
                          fileCount: target.fileCount, totalBytes: target.totalBytes,
                          leftAlone: leftAlone, skippedInside: target.skipped.count)
        }
        expectedLevel = plan.actionableTargets.map(\.assurance.level).min()
    }
}
