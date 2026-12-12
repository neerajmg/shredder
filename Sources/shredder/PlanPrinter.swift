import Foundation
import ShredKit

/// Prints a preview of what shredding will do, and the final report.
enum PlanPrinter {
    static func printPlan(_ plan: ShredPlan, hardware: HardwareInfo, showNames: Bool) {
        for (index, target) in plan.targets.enumerated() {
            let name = showNames ? target.requestedPath : "Item \(index + 1)"
            Terminal.out(name)
            if let refusal = target.refusal {
                Terminal.out("  REFUSED: \(refusal)")
                Terminal.out()
                continue
            }
            let folders = target.entries.filter { $0.entry.kind == .directory }.count
            let others = target.entries.filter { $0.entry.kind == .symlink || $0.entry.kind == .other }.count
            var contents = "\(target.fileCount) file(s), \(Terminal.bytes(target.totalBytes))"
            if folders > 0 { contents += ", \(folders) folder(s)" }
            if others > 0 { contents += ", \(others) link(s)/other" }
            Terminal.out("  Contents:  \(contents)")
            if let volume = target.volume {
                Terminal.out("  Location:  \(volume.summary)")
            }
            if let strategy = target.strategy {
                Terminal.out("  Method:    \(method(strategy))")
                for note in strategy.notes { Terminal.out("             \(note)") }
            }
            printAssurance(target.assurance, indent: "  ", hiding: target.copies)
            if target.copiesChecked {
                if target.copies.isEmpty {
                    Terminal.out("  Copies:    none found (snapshots, Time Machine, cloud)")
                } else {
                    Terminal.out("  Copies found:")
                    for copy in target.copies {
                        Terminal.out("    - \(copy.detail)")
                        Terminal.out("      Fix: \(copy.remedy)")
                    }
                }
            }
            let refusedEntries = target.entries.filter { $0.refusal != nil }
            if !refusedEntries.isEmpty {
                Terminal.out("  Left alone: \(refusedEntries.count) item(s)")
                for entry in refusedEntries.prefix(10) {
                    let label = showNames ? entry.entry.path : "an item"
                    Terminal.out("    - \(label): \(entry.refusal ?? "")")
                }
            }
            if !target.skipped.isEmpty {
                Terminal.out("  Skipped inside: \(target.skipped.count) item(s) (other volumes or unreadable)")
            }
            Terminal.out()
        }
        if let lowest = plan.actionableTargets.map(\.assurance.level).min() {
            Terminal.out("Expected result: \(lowest.banner)  (chip: \(chipName(hardware.chip)))")
        }
    }

    /// Copies are listed separately, so their lines are left out here.
    static func printAssurance(_ assurance: Assurance, indent: String, hiding copies: [CopyFinding] = []) {
        Terminal.out("\(indent)Level:     \(assurance.level.banner)")
        if assurance.deviceLevel != assurance.level {
            Terminal.out("\(indent)  Storage:  \(assurance.deviceLevel.banner) on its own. \(assurance.basis)")
        } else {
            Terminal.out("\(indent)  Why:      \(assurance.basis)")
        }
        let copyDetails = Set(copies.map(\.detail))
        let copyRemedies = Set(copies.map(\.remedy))
        for risk in assurance.residualRisks where !copyDetails.contains(risk) {
            Terminal.out("\(indent)  Risk:     \(risk)")
        }
        for action in assurance.toRaise where !copyRemedies.contains(action) {
            Terminal.out("\(indent)  To raise: \(action)")
        }
    }

    static func method(_ strategy: Strategy) -> String {
        if strategy.overwrites {
            let passes = strategy.overwritePasses == 1 ? "1 random pass" : "\(strategy.overwritePasses) random passes"
            return "overwrite (\(passes)\(strategy.verify ? ", read-back check" : "")), rename, delete"
        }
        return "remove saved versions, empty, rename, delete"
    }

    static func chipName(_ chip: HardwareInfo.Chip) -> String {
        switch chip {
        case .appleSilicon: return "Apple silicon"
        case .intelT2: return "Intel with T2"
        case .intel: return "Intel without T2"
        }
    }

    static func printReport(_ report: ShredReport, showNames: Bool) {
        Terminal.out()
        Terminal.out(report.cancelled ? "Stopped." : "Done.")
        Terminal.out("  Shredded or deleted: \(report.succeededCount) item(s), \(Terminal.bytes(report.bytesOverwritten)) overwritten")
        if report.problemCount > 0 {
            Terminal.out("  Problems: \(report.problemCount) item(s)")
            for item in report.items where !item.succeeded {
                let label = showNames ? item.path : "an item"
                Terminal.out("    - \(label): \(item.outcome.rawValue)\(item.message.map { ", \($0)" } ?? "")")
            }
        }
        for wipe in report.wipes {
            Terminal.out("  Free space wiped on \(wipe.volumeSummary): \(Terminal.bytes(wipe.bytesWritten))\(wipe.cancelled ? " (stopped early)" : "")")
            for note in wipe.notes { Terminal.out("    Note: \(note)") }
        }
        for (index, target) in report.targets.enumerated() {
            let name = showNames ? target.path : "Item \(index + 1)"
            Terminal.out()
            Terminal.out(name)
            printAssurance(target.assurance, indent: "  ", hiding: target.copies)
            for copy in target.copies {
                Terminal.out("  Copy left: \(copy.detail)")
                Terminal.out("    Fix:     \(copy.remedy)")
            }
        }
        if let level = report.overallLevel {
            Terminal.out()
            Terminal.out("Result: \(level.banner)")
        }
    }
}
