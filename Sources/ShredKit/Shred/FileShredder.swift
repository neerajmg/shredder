import Darwin
import Foundation

/// Previews and performs shredding. `plan` touches nothing; `execute`
/// re-checks every item against the preview before destroying it.
public final class FileShredder: @unchecked Sendable {
    public let options: ShredOptions
    let inspector: VolumeInspector
    let hardware: HardwareInfo
    let safety: SafetyGuard
    let copyChecker: CopyChecking?
    let containers: ContainerStore?

    public init(options: ShredOptions, inspector: VolumeInspector, hardware: HardwareInfo,
                safety: SafetyGuard, copyChecker: CopyChecking?, containers: ContainerStore? = nil) {
        self.options = options
        self.inspector = inspector
        self.hardware = hardware
        self.safety = safety
        self.copyChecker = copyChecker
        self.containers = containers
    }

    /// Files inside an open Shredder container: their leftovers are
    /// ciphertext under a key that exists only on this Mac.
    static func containerStrategy(_ base: Strategy, containerName: String) -> Strategy {
        var strategy = base
        strategy.assurance = Assurance(
            level: .strong,
            basis: "Inside the Shredder container \"\(containerName)\": leftovers are ciphertext under a key that exists only on this Mac",
            residualRisks: ["Until the container is destroyed, someone with this Mac and your login could open it"],
            toRaise: ["Destroy the container when nothing in it is needed any more (Certain)"])
        strategy.freeSpaceWipeHelps = false
        return strategy
    }

    // MARK: - Preview

    public func plan(paths: [String]) -> ShredPlan {
        var seen = Set<String>()
        var targets: [ShredTarget] = []
        for raw in paths {
            let target = planTarget(raw)
            // The same item requested twice (or a path inside another request)
            // would be shredded twice; keep the first.
            if !target.path.isEmpty {
                if seen.contains(target.path) || seen.contains(where: { target.path.hasPrefix($0 + "/") }) {
                    continue
                }
                seen.insert(target.path)
            }
            targets.append(target)
        }
        return ShredPlan(targets: targets, options: options)
    }

    private func refused(_ raw: String, path: String = "", _ reason: String, volume: VolumeInfo? = nil) -> ShredTarget {
        ShredTarget(requestedPath: raw, path: path, volume: volume, strategy: nil, entries: [], skipped: [],
                    copies: [], copiesChecked: false, refusal: reason,
                    assurance: Assurance(level: .weak, basis: reason), caps: [], fileCount: 0, totalBytes: 0,
                    bytesPerPass: 0)
    }

    private func planTarget(_ raw: String) -> ShredTarget {
        let path: String
        switch safety.check(raw) {
        case .success(let p): path = p
        case .failure(.refused(_, let reason)): return refused(raw, reason)
        case .failure(let error): return refused(raw, error.message(showPath: false))
        }

        let volume: VolumeInfo
        do {
            volume = try inspector.volume(forPath: path)
        } catch {
            return refused(raw, path: path, "Couldn't identify the volume holding this item")
        }
        var strategy = StrategyPlanner.plan(volume: volume, hardware: hardware, options: options)
        if volume.isDiskImage, let container = containers?.record(forMountPoint: volume.mountPoint) {
            strategy = Self.containerStrategy(strategy, containerName: container.name)
        }
        if let refusal = strategy.refusal {
            return refused(raw, path: path, refusal, volume: volume)
        }

        let walked: (entries: [WalkEntry], skipped: [SkippedEntry])
        do {
            walked = try TreeWalker.postOrder(path)
        } catch {
            return refused(raw, path: path, "Couldn't read this item")
        }

        var planned: [PlannedEntry] = []
        var fileCount = 0
        var totalBytes: Int64 = 0
        var bytesPerPass: Int64 = 0
        let blockSize = Int64(max(volume.blockSize, 512))
        var earliestBirth = Date.distantFuture
        var hardlinked = 0, compressed = 0, sharing = 0, placeholders = 0
        for entry in walked.entries {
            earliestBirth = min(earliestBirth, entry.stat.birthDate)
            guard entry.kind == .file else {
                planned.append(PlannedEntry(entry: entry, facts: nil, refusal: nil, deleteOnly: false))
                continue
            }
            let facts = (try? FileFacts.gather(entry.path)) ?? FileFacts(stat: entry.stat, mayShareBlocks: false)
            var refusal: String?
            if facts.isHardlinked && !options.allowHardlinks {
                refusal = "Has \(facts.stat.nlink - 1) other name(s) (hard links). Overwriting would destroy the data under every name"
                hardlinked += 1
            }
            if facts.isDataless { placeholders += 1 }
            if facts.isCompressed { compressed += 1 }
            if facts.mayShareBlocks { sharing += 1 }
            if refusal == nil {
                fileCount += 1
                if !facts.isDataless {
                    totalBytes += facts.stat.size
                    bytesPerPass += (facts.stat.size + blockSize - 1) / blockSize * blockSize
                }
            }
            planned.append(PlannedEntry(entry: entry, facts: facts, refusal: refusal, deleteOnly: facts.isDataless))
        }

        var copies: [CopyFinding] = []
        var copiesChecked = false
        if let copyChecker {
            copies = copyChecker.findCopies(path: path, volume: volume,
                                            earliestBirth: earliestBirth == .distantFuture ? Date() : earliestBirth)
            copiesChecked = true
        }

        var caps: [AssuranceCap] = []
        if !copiesChecked {
            caps.append(AssuranceCap(level: .strong, risk: "Other copies (snapshots, backups, cloud) weren't checked"))
        }
        for copy in copies {
            caps.append(AssuranceCap(level: .weak, risk: copy.detail, toRaise: copy.remedy))
        }
        if hardlinked > 0 {
            caps.append(AssuranceCap(level: .weak, risk: "\(hardlinked) hard-linked file(s) will be left alone",
                                     toRaise: "Shred them with --allow-hardlinks once you've checked their other names"))
        }
        if placeholders > 0 {
            caps.append(AssuranceCap(level: .weak, risk: "\(placeholders) cloud placeholder(s): the data lives only in the cloud, which this tool can't reach",
                                     toRaise: "Delete them from the cloud service and empty its trash (iCloud keeps Recently Deleted for 30 days)"))
        }
        if sharing > 0 {
            caps.append(AssuranceCap(level: .weak, risk: "\(sharing) file(s) share data blocks with a copy (an APFS clone or snapshot) that keeps the data",
                                     toRaise: "Find and shred the copies, or purge local snapshots"))
        }
        if compressed > 0 && strategy.overwrites && !strategy.freeSpaceWipeHelps {
            caps.append(AssuranceCap(level: .weak, risk: "\(compressed) file(s) are stored compressed by macOS; their original blocks can't be overwritten in place"))
        } else if compressed > 0 && strategy.overwrites {
            // A free-space wipe covers the original compressed blocks.
            caps.append(AssuranceCap(level: nil, risk: "\(compressed) file(s) are stored compressed by macOS; a free-space wipe is needed to cover their original blocks"))
        }
        if !walked.skipped.isEmpty {
            caps.append(AssuranceCap(level: nil, risk: "\(walked.skipped.count) item(s) inside will be left alone (other volumes or unreadable)"))
        }
        let assurance = strategy.assurance.applying(caps)

        return ShredTarget(requestedPath: raw, path: path, volume: volume, strategy: strategy, entries: planned,
                           skipped: walked.skipped, copies: copies, copiesChecked: copiesChecked, refusal: nil,
                           assurance: assurance, caps: caps, fileCount: fileCount, totalBytes: totalBytes,
                           bytesPerPass: bytesPerPass)
    }

    // MARK: - Execution

    public func execute(_ plan: ShredPlan,
                        progress: (@Sendable (ShredProgress) -> Void)? = nil,
                        wipeProgress: (@Sendable (FreeSpaceProgress) -> Void)? = nil,
                        isCancelled: (@Sendable () -> Bool)? = nil) -> ShredReport {
        let started = Date()
        var state = ShredProgress(itemsDone: 0, itemsTotal: plan.itemCount, bytesDone: 0,
                                  bytesTotal: plan.bytesToWrite)
        var items: [ItemResult] = []
        var cancelled = false
        var done: [(target: ShredTarget, items: [ItemResult], caps: [AssuranceCap])] = []

        for target in plan.targets where !target.isRefused && target.strategy != nil {
            guard let strategy = target.strategy else { continue }
            var targetItems: [ItemResult] = []
            for planned in target.entries {
                if cancelled || isCancelled?() == true {
                    cancelled = true
                    break
                }
                let (result, stopped) = execute(planned, strategy: strategy, volume: target.volume, onBytes: { n in
                    state.bytesDone += n
                    progress?(state)
                }, isCancelled: isCancelled)
                if stopped { cancelled = true }
                targetItems.append(result)
                state.itemsDone += 1
                progress?(state)
            }
            for skippedEntry in target.skipped {
                targetItems.append(ItemResult(path: skippedEntry.path, kind: .other, outcome: .skipped,
                                              bytesOverwritten: 0, verified: nil, message: skippedEntry.reason))
            }
            POSIX.syncDirectory(POSIX.parent(of: target.path))
            var caps: [AssuranceCap] = []
            if targetItems.contains(where: { $0.outcome == .verifyFailed }) {
                caps.append(AssuranceCap(level: .weak, risk: "The read-back check failed for some files"))
            }
            if targetItems.contains(where: { $0.outcome == .failed || $0.outcome == .skipped }) || cancelled {
                caps.append(AssuranceCap(level: .weak,
                                         risk: cancelled ? "Stopped before finishing" : "Some items couldn't be shredded",
                                         toRaise: "Check the items listed as skipped or failed"))
            }
            done.append((target, targetItems, caps))
            items.append(contentsOf: targetItems)
            if cancelled { break }
        }

        // Optional free-space wipe, once per volume involved.
        var wipes: [String: FreeSpaceWipeReport] = [:]
        var wipeErrors: [String: String] = [:]
        if options.thenWipeFree && !cancelled {
            let wiper = FreeSpaceWiper()
            var seen = Set<String>()
            for entry in done {
                guard let volume = entry.target.volume, !seen.contains(volume.mountPoint) else { continue }
                seen.insert(volume.mountPoint)
                if let refusal = FreeSpaceWiper.refusal(for: volume) {
                    wipeErrors[volume.mountPoint] = refusal
                    continue
                }
                do {
                    var wipeOptions = options.freeSpace
                    wipeOptions.declaredRotational = options.declaredRotational
                    let report = try wiper.wipe(volume, options: wipeOptions, progress: wipeProgress,
                                                isCancelled: isCancelled)
                    wipes[volume.mountPoint] = report
                    if report.cancelled { cancelled = true }
                } catch let error as ShredError {
                    wipeErrors[volume.mountPoint] = error.message(showPath: false)
                } catch {
                    wipeErrors[volume.mountPoint] = error.localizedDescription
                }
            }
        }

        var targetResults: [TargetResult] = []
        for target in plan.targets where target.isRefused || target.strategy == nil {
            targetResults.append(TargetResult(path: target.requestedPath, volumeSummary: target.volume?.summary,
                                              assurance: target.assurance, copies: [], notes: [],
                                              succeeded: 0, problems: 1, freeSpaceWiped: false,
                                              volume: target.volume))
            items.append(ItemResult(path: target.requestedPath, kind: .other, outcome: .skipped,
                                    bytesOverwritten: 0, verified: nil, message: target.refusal))
        }
        for entry in done {
            let target = entry.target
            let mount = target.volume?.mountPoint ?? ""
            var caps = target.caps + entry.caps
            var base = target.strategy?.assurance ?? target.assurance
            if let wipe = wipes[mount], !wipe.cancelled {
                // After a wipe, the volume's post-wipe level becomes the basis
                // when it is higher (for example APFS or HFS+ on a hard disk).
                base = wipe.assurance.level >= base.level ? wipe.assurance : base
            } else if let reason = wipeErrors[mount] {
                caps.append(AssuranceCap(level: nil, risk: "Free space wasn't wiped: \(reason)"))
            }
            let problems = entry.items.filter { !$0.succeeded }.count
            targetResults.append(TargetResult(path: target.path, volumeSummary: target.volume?.summary,
                                              assurance: base.applying(caps), copies: target.copies,
                                              notes: target.strategy?.notes ?? [],
                                              succeeded: entry.items.count - problems, problems: problems,
                                              freeSpaceWiped: wipes[mount].map { !$0.cancelled } ?? false,
                                              volume: target.volume,
                                              freeSpaceWipeHelps: target.strategy?.freeSpaceWipeHelps ?? false))
        }

        return ShredReport(targets: targetResults, items: items, wipes: Array(wipes.values),
                           startedAt: started, finishedAt: Date(), cancelled: cancelled)
    }

    /// Shreds one previewed item. The Bool is true when the user stopped the run.
    private func execute(_ planned: PlannedEntry, strategy: Strategy, volume: VolumeInfo?,
                         onBytes: (Int64) -> Void, isCancelled: (@Sendable () -> Bool)?) -> (ItemResult, Bool) {
        let entry = planned.entry
        var result = ItemResult(path: entry.path, kind: entry.kind, outcome: .failed, bytesOverwritten: 0,
                                verified: nil, message: nil)
        if let refusal = planned.refusal {
            result.outcome = .skipped
            result.message = refusal
            return (result, false)
        }
        do {
            // The item must still be the very same object that was previewed.
            let now = try POSIX.lstat(entry.path)
            guard now.sameObject(as: entry.stat), now.fileType == entry.stat.fileType else {
                throw ShredError.changedSincePreview(path: entry.path)
            }
            switch entry.kind {
            case .file:
                let (bytes, verified) = try shredFileContents(planned, current: now, strategy: strategy,
                                                              volume: volume, onBytes: onBytes,
                                                              isCancelled: isCancelled)
                result.bytesOverwritten = bytes
                result.verified = verified
                try removeItem(entry.path, isDirectory: false, renamePasses: strategy.renamePasses)
                if verified == false {
                    result.outcome = .verifyFailed
                    result.message = ShredError.verifyFailed(path: entry.path).message(showPath: false)
                } else {
                    result.outcome = strategy.overwrites && !planned.deleteOnly && bytes > 0 ? .shredded : .deleted
                }
            case .directory:
                try removeItem(entry.path, isDirectory: true, renamePasses: strategy.renamePasses)
                result.outcome = .deleted
            case .symlink, .other:
                try removeItem(entry.path, isDirectory: false, renamePasses: strategy.renamePasses)
                result.outcome = .deleted
            }
        } catch ShredError.aborted {
            result.outcome = .failed
            result.message = "Stopped while overwriting: the file is partly overwritten and was not deleted"
            return (result, true)
        } catch let error as ShredError {
            if case .changedSincePreview = error {
                result.outcome = .skipped
            }
            result.message = error.message(showPath: false)
        } catch {
            result.message = error.localizedDescription
        }
        return (result, false)
    }

    /// Overwrites (when the strategy says so) and truncates a file's data.
    /// Returns bytes written and the read-back result.
    private func shredFileContents(_ planned: PlannedEntry, current: FileStat, strategy: Strategy,
                                   volume: VolumeInfo?, onBytes: (Int64) -> Void,
                                   isCancelled: (@Sendable () -> Bool)?) throws -> (Int64, Bool?) {
        let path = planned.entry.path
        // Never open a cloud placeholder: that would download it.
        if planned.deleteOnly { return (0, nil) }

        if options.removeVersions {
            DocumentVersions.removeOtherVersions(of: path)
        }
        try makeWritable(path, current)

        let fd = open(path, O_RDWR | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw ShredError.posix(operation: "open", path: path, code: errno) }
        defer { close(fd) }
        let opened = try POSIX.fstat(fd, path: path)
        guard opened.sameObject(as: planned.entry.stat) else {
            throw ShredError.changedSincePreview(path: path)
        }

        var written: Int64 = 0
        var verified: Bool?
        if strategy.overwrites && opened.size > 0 {
            let regions = OverwriteEngine.dataRegions(fd: fd, size: opened.size,
                                                      blockSize: Int64(volume?.blockSize ?? 4096),
                                                      sparse: planned.facts?.isSparse ?? false)
            let outcome = try OverwriteEngine.overwrite(fd: fd, path: path, regions: regions,
                                                        passes: strategy.overwritePasses, verify: strategy.verify,
                                                        progress: onBytes,
                                                        isCancelled: { isCancelled?() ?? false })
            written = outcome.bytesWritten
            verified = outcome.verified
            written += ExtendedAttributes.overwriteResourceFork(of: path)
        }
        ExtendedAttributes.scrubAll(of: path)
        // Truncating frees the blocks now; on SSDs this lets the drive trim them.
        if ftruncate(fd, 0) != 0 {
            throw ShredError.posix(operation: "truncate", path: path, code: errno)
        }
        // After an overwrite, make sure the truncation reaches the disk before
        // the name goes. Without an overwrite there is nothing to order.
        if written > 0 { POSIX.fullSync(fd) }
        return (written, verified)
    }

    private func makeWritable(_ path: String, _ st: FileStat) throws {
        let blocking = UInt32(UF_IMMUTABLE | UF_APPEND)
        if st.flags & blocking != 0 {
            if lchflags(path, st.flags & ~blocking) != 0 {
                throw ShredError.posix(operation: "clear locked flag", path: path, code: errno)
            }
        }
        let needed = UInt16(S_IRUSR | S_IWUSR)
        if st.mode & needed != needed {
            if chmod(path, (st.mode & 0o7777) | needed) != 0 {
                throw ShredError.posix(operation: "chmod", path: path, code: errno)
            }
        }
    }

    /// Renames an item to random names and resets its dates (where that
    /// overwrites the old values in place), then deletes it. On APFS and HFS+
    /// every metadata change writes a new copy of the record, so both are skipped.
    private func removeItem(_ path: String, isDirectory: Bool, renamePasses: Int) throws {
        let finalPath = try NameScrubber.scrub(path, passes: renamePasses)
        if renamePasses > 0 { resetDates(finalPath) }
        if isDirectory {
            if rmdir(finalPath) != 0 {
                let code = errno
                if code == ENOTEMPTY {
                    throw ShredError.refused(path: path, reason: "Folder not empty: some items inside were left alone")
                }
                throw ShredError.posix(operation: "remove folder", path: path, code: code)
            }
        } else if unlink(finalPath) != 0 {
            throw ShredError.posix(operation: "delete", path: path, code: errno)
        }
        // Where names were overwritten in place (FAT, exFAT), flush the folder
        // now; elsewhere one flush per target at the end is enough.
        if renamePasses > 0 { POSIX.syncDirectory(POSIX.parent(of: finalPath)) }
    }

    private func resetDates(_ path: String) {
        var times = [timeval(tv_sec: 0, tv_usec: 0), timeval(tv_sec: 0, tv_usec: 0)]
        _ = lutimes(path, &times)
    }
}
