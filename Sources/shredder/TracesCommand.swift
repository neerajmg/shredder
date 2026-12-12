import Darwin
import Foundation
import ShredKit

enum TracesCommand {
    static let help = """
    shredder traces <action>
      list                                  What each module looks at
      scan  [--modules a,b] [--name FILE]   Look for traces; changes nothing
      clean [--modules a,b] [--name FILE]   Remove them (asks first)
        --name FILE      A file name to look for in histories (repeatable)
        --everything     Clear whole histories, not just entries naming your files
        --yes            Don't ask for confirmation
    Default modules: \(TraceRegistry.defaults.map(\.id).joined(separator: ", "))
    Opt-in modules:  \(TraceRegistry.all.filter(\.optIn).map(\.id).joined(separator: ", "))
    """

    static func run(_ arguments: [String]) throws -> Int32 {
        guard let action = arguments.first, ["list", "scan", "clean"].contains(action) else {
            Terminal.out(help)
            return ExitCode.usage
        }
        if action == "list" {
            for module in TraceRegistry.all {
                var tags: [String] = []
                if module.optIn { tags.append("opt-in") }
                if module.needsAdmin { tags.append("admin") }
                if module.targeted { tags.append("needs --name or --everything") }
                Terminal.out("\(module.id)\(tags.isEmpty ? "" : "  [\(tags.joined(separator: ", "))]")")
                Terminal.out("  \(module.title): \(module.explanation)")
            }
            return ExitCode.ok
        }
        let args = try ArgumentParser.parse(Array(arguments.dropFirst()), flags: ["--everything", "--yes", "--json"],
                                            valued: ["--modules", "--name"])
        let modules = try args.values["--modules"].map {
            try TraceRegistry.modules(named: $0.split(separator: ",").map { String($0).trimmingCharacters(in: .whitespaces) })
        } ?? TraceRegistry.defaults
        let environment = ShredEnvironment()
        let context = TraceContext(user: environment.user, names: args.allValues["--name"] ?? [],
                                   everything: args.has("--everything"),
                                   shredder: environment.shredder(options: ShredOptions()),
                                   inspector: environment.inspector)

        let scans = modules.map { $0.scan(context) }
        if action == "scan" || !args.has("--json") {
            if args.has("--json") && action == "scan" {
                try JSONOutput.print(scans)
                return ExitCode.ok
            }
            Terminal.out("Traces found:")
            printResults(scans)
            if !FullDiskAccess.granted(home: environment.user.homeDirectory) {
                Terminal.out("Some places need Full Disk Access for this tool (System Settings > Privacy & Security > Full Disk Access).")
            }
        }
        guard action == "clean" else { return ExitCode.ok }

        let actionable = zip(modules, scans).filter { $0.1.blocked == nil && $0.1.count > 0 }.map(\.0)
        guard !actionable.isEmpty else {
            Terminal.out("Nothing to clean.")
            return ExitCode.ok
        }
        if !args.has("--yes") {
            let names = actionable.map(\.title).joined(separator: ", ")
            guard Terminal.ask("Clean: \(names)? Type 'clean' to continue: ") == "clean" else {
                Terminal.out("Cancelled. Nothing was changed.")
                return ExitCode.aborted
            }
        }
        let cleaned = actionable.map { $0.clean(context) }
        if args.has("--json") {
            try JSONOutput.print(cleaned)
        } else {
            Terminal.out()
            Terminal.out("Cleaned:")
            printResults(cleaned)
            Terminal.out()
            Terminal.out("This reduces traces; it can't remove them everywhere. Out of this tool's reach:")
            for place in TraceRegistry.unreachable { Terminal.out("  - \(place)") }
        }
        return cleaned.contains { !$0.errors.isEmpty } ? ExitCode.problems : ExitCode.ok
    }

    static func printResults(_ results: [TraceResult]) {
        for result in results {
            if let blocked = result.blocked {
                Terminal.out("  \(result.title): skipped. \(blocked)")
                continue
            }
            Terminal.out("  \(result.title): \(result.detail)")
            for error in result.errors { Terminal.out("    Problem: \(error)") }
        }
    }
}
