import Darwin
import Foundation
import ShredKit

/// `shredder run-job <folder>`: runs a job the app prepared, as root.
/// Every input is checked again here; the app is not trusted blindly.
enum RunJobCommand {
    static func run(_ arguments: [String]) throws -> Int32 {
        guard getuid() == 0 else {
            Terminal.err("run-job is used by the Shredder app and needs admin rights")
            return ExitCode.usage
        }
        guard arguments.count == 1 else { throw UsageError("run-job needs a job folder") }
        let folder = JobFolder(path: arguments[0])
        let (job, user) = try folder.loadVerifiedJob()
        let inspector = VolumeInspector()
        let result: JobResult
        do {
            result = try perform(job.action, user: user, inspector: inspector, folder: folder)
        } catch let error as ShredError {
            result = JobResult(ok: false, message: error.message(showPath: false))
        } catch {
            result = JobResult(ok: false, message: error.localizedDescription)
        }
        try folder.writeResult(result, owner: user)
        return result.ok ? ExitCode.ok : ExitCode.problems
    }

    static func perform(_ action: PrivilegedJob.Action, user: UserContext, inspector: VolumeInspector,
                        folder: JobFolder) throws -> JobResult {
        switch action {
        case .wipeDrive(let identity, let settings):
            let report = try DriveWiper(inspector: inspector, user: user).wipe(
                identity, options: settings.options,
                progress: { progress in
                    folder.writeProgress(JobProgress(message: describe(progress.phase),
                                                     fraction: overall(progress)), owner: user)
                },
                isCancelled: { folder.isCancelled })
            var details = ["Written: \(ByteCountFormatter.string(fromByteCount: report.bytesWritten, countStyle: .file)) in \(report.passes) pass(es)"]
            if let verified = report.verified {
                details.append("Read-back check (\(report.verifyMode.rawValue)): \(verified ? "passed" : "FAILED")")
            }
            if !report.cryptoErasedVolumes.isEmpty {
                details.append("Encrypted volumes deleted first: \(report.cryptoErasedVolumes.joined(separator: ", "))")
            }
            details += report.notes
            return JobResult(ok: !report.cancelled && report.verified != false,
                             message: report.cancelled ? "Stopped" : "Drive wiped", assurance: report.assurance,
                             details: details, cancelled: report.cancelled)

        case .purgeSnapshots(let path, let names):
            guard POSIX.exists(path) else { throw ShredError.invalidArgument("The item is gone") }
            let volume = try inspector.volume(forPath: path)
            // Only snapshots that exist on that volume right now, never protected ones.
            let existing = Set(CopyFinder(inspector: inspector, homeDirectory: user.homeDirectory)
                .snapshots(of: volume).map(\.name))
            let targets = names.filter { existing.contains($0) && !SnapshotPurger.isProtected($0) }
            let outcome = try SnapshotPurger.purge(targets, volume: volume)
            return JobResult(ok: outcome.failed.isEmpty, message: "Deleted \(outcome.deleted.count) snapshot(s)",
                             details: outcome.failed.map { "Couldn't delete \($0.key): \($0.value)" })

        case .traces(let ids, let names, let everything):
            let modules = try TraceRegistry.modules(named: ids)
            let context = TraceContext(user: user, names: names, everything: everything, shredder: nil,
                                       inspector: inspector)
            var details: [String] = []
            var ok = true
            for (index, module) in modules.enumerated() {
                folder.writeProgress(JobProgress(message: module.title, fraction: Double(index) / Double(modules.count)),
                                     owner: user)
                let result = module.clean(context)
                if let blocked = result.blocked {
                    details.append("\(result.title): skipped. \(blocked)")
                    ok = false
                } else {
                    details.append("\(result.title): \(result.detail)")
                }
                details += result.errors.map { "  Problem: \($0)" }
                if !result.errors.isEmpty { ok = false }
            }
            return JobResult(ok: ok, message: "Admin cleanup finished", details: details)
        }
    }

    /// Plain words for the app's progress screen.
    static func describe(_ phase: DriveWipeProgress.Phase) -> String {
        switch phase {
        case .checking, .unmounting: return "Getting the drive ready"
        case .cryptoErase: return "Destroying the drive's encryption keys"
        case .writing(let pass, let of): return of > 1 ? "Erasing (step \(pass) of \(of))" : "Erasing"
        case .verifying: return "Checking that everything was erased"
        case .trimming, .reformatting: return "Finishing up"
        }
    }

    /// One fraction for the whole job, so the bar never jumps back between steps.
    static func overall(_ progress: DriveWipeProgress) -> Double {
        switch progress.phase {
        case .checking, .cryptoErase, .unmounting: return 0.01
        case .writing(let pass, let of):
            return 0.02 + 0.88 * (Double(pass - 1) + progress.fraction) / Double(max(of, 1))
        case .verifying: return 0.90 + 0.08 * progress.fraction
        case .trimming, .reformatting: return 0.99
        }
    }
}
