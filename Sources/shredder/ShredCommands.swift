import Foundation
import ShredKit

enum ExitCode {
    static let ok: Int32 = 0
    static let problems: Int32 = 1
    static let usage: Int32 = 2
    static let aborted: Int32 = 3
}

/// Shared setup for commands that shred.
struct ShredEnvironment {
    let user = UserContext.current()
    let hardware = HardwareInfo.current()
    let inspector = VolumeInspector()

    func shredder(options: ShredOptions) -> FileShredder {
        FileShredder(options: options, inspector: inspector, hardware: hardware,
                     safety: user.safetyGuard(),
                     copyChecker: CopyFinder(inspector: inspector, homeDirectory: user.homeDirectory),
                     containers: ContainerStore(user: user, hardware: hardware, inspector: inspector))
    }
}

enum InspectCommand {
    static func run(_ arguments: [String]) throws -> Int32 {
        let args = try ArgumentParser.parse(arguments, flags: ["--declare-hdd", "--json", "--hide-names"], valued: [])
        guard !args.positionals.isEmpty else { throw UsageError("inspect needs at least one path") }
        var options = ShredOptions()
        options.declaredRotational = args.has("--declare-hdd")
        let environment = ShredEnvironment()
        let plan = environment.shredder(options: options).plan(paths: args.positionals)
        if args.has("--json") {
            try JSONOutput.print(PlanSummary(plan))
        } else {
            PlanPrinter.printPlan(plan, hardware: environment.hardware, showNames: !args.has("--hide-names"))
        }
        return plan.targets.contains(where: \.isRefused) ? ExitCode.problems : ExitCode.ok
    }
}

enum ShredCommand {
    static let flags: Set<String> = [
        "--from-stdin", "--force-overwrite", "--no-verify", "--declare-hdd", "--allow-hardlinks",
        "--dry-run", "--yes", "--verbose", "--hide-names", "--json", "--then-wipe-free",
    ]

    static func run(_ arguments: [String]) throws -> Int32 {
        let args = try ArgumentParser.parse(arguments, flags: flags, valued: ["--passes"])
        var paths = args.positionals
        if args.has("--from-stdin") {
            paths += Terminal.readPathsFromStdin()
        }
        guard !paths.isEmpty else { throw UsageError("shred needs at least one path (or --from-stdin)") }

        var options = ShredOptions()
        options.passes = try args.int("--passes", default: 1)
        guard (1...35).contains(options.passes) else { throw UsageError("--passes must be between 1 and 35") }
        options.forceOverwrite = args.has("--force-overwrite")
        options.verify = !args.has("--no-verify")
        options.declaredRotational = args.has("--declare-hdd")
        options.allowHardlinks = args.has("--allow-hardlinks")
        options.thenWipeFree = args.has("--then-wipe-free")

        let environment = ShredEnvironment()
        let shredder = environment.shredder(options: options)
        let plan = shredder.plan(paths: paths)
        let json = args.has("--json")
        // Names are shown in the preview so you can check what will be destroyed;
        // results hide them unless --verbose.
        let showNamesInPreview = !args.has("--hide-names")

        if !json || args.has("--dry-run") {
            if json {
                try JSONOutput.print(PlanSummary(plan))
            } else {
                PlanPrinter.printPlan(plan, hardware: environment.hardware, showNames: showNamesInPreview)
            }
        }
        if args.has("--dry-run") {
            if !json { Terminal.out("Dry run: nothing was changed.") }
            return ExitCode.ok
        }
        guard plan.itemCount > 0 else {
            Terminal.err("Nothing to shred.")
            return ExitCode.problems
        }

        if !args.has("--yes") {
            guard let answer = Terminal.ask("This permanently destroys \(plan.itemCount) item(s). Type 'shred' to continue: ") else {
                Terminal.err("No terminal to confirm on. Use --yes to confirm in scripts.")
                return ExitCode.aborted
            }
            guard answer == "shred" else {
                Terminal.out("Cancelled. Nothing was changed.")
                return ExitCode.aborted
            }
        }

        let interrupt = InterruptFlag.install()
        let report = shredder.execute(plan, progress: json ? nil : ProgressLine.make(),
                                      wipeProgress: json ? nil : WipeProgressLine.make(),
                                      isCancelled: { interrupt.isSet })
        ProgressLine.finish()
        if json {
            try JSONOutput.print(report)
        } else {
            PlanPrinter.printReport(report, showNames: args.has("--verbose"))
            if showNamesInPreview {
                Terminal.out("Tip: clear this terminal window (Cmd+K) to remove the file names from its scrollback.")
            }
        }
        if !args.has("--from-stdin") && Terminal.stdinIsTTY {
            Terminal.err("Note: your shell may have saved this command, file names included, in its history file. Remove those lines with: shredder traces clean --modules shell-history --name <file name>. Next time use --from-stdin or the Shredder app.")
        }
        return report.problemCount == 0 && !report.cancelled ? ExitCode.ok : ExitCode.problems
    }
}

/// Ctrl-C stops between chunks instead of killing the process mid-write.
final class InterruptFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    private var source: DispatchSourceSignal?

    var isSet: Bool {
        lock.lock(); defer { lock.unlock() }
        return value
    }

    static func install() -> InterruptFlag {
        let flag = InterruptFlag()
        signal(SIGINT, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: SIGINT, queue: .global())
        source.setEventHandler {
            flag.lock.lock()
            flag.value = true
            flag.lock.unlock()
            Terminal.err("\nStopping after the current chunk...")
        }
        source.resume()
        flag.source = source
        return flag
    }
}

enum ProgressLine {
    static func make() -> @Sendable (ShredProgress) -> Void {
        let throttle = Throttle()
        return { progress in
            guard throttle.shouldEmit() || progress.itemsDone == progress.itemsTotal else { return }
            let percent = Int(progress.fraction * 100)
            let line = "\r  \(percent)%  \(progress.itemsDone)/\(progress.itemsTotal) items  \(Terminal.bytes(progress.bytesDone)) written   "
            FileHandle.standardError.write(Data(line.utf8))
        }
    }

    static func finish() {
        FileHandle.standardError.write(Data("\n".utf8))
    }

    final class Throttle: @unchecked Sendable {
        private let lock = NSLock()
        private var last = Date.distantPast

        func shouldEmit() -> Bool {
            lock.lock(); defer { lock.unlock() }
            let now = Date()
            guard now.timeIntervalSince(last) > 0.2 else { return false }
            last = now
            return true
        }
    }
}
