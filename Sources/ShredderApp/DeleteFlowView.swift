import AppKit
import ShredKit
import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class DeleteModel: ObservableObject {
    enum Stage: Equatable { case list, running, result }

    @Published var stage: Stage = .list
    @Published var paths: [String] = []
    @Published var plan: ShredPlan?
    @Published var checking = false
    @Published var progressText = ""
    @Published var progress = 0.0
    @Published var report: ShredReport?
    @Published var outcome: PlainOutcome?
    @Published var tracesCleaned = 0
    // Fixes after the run
    @Published var fixing: String?
    @Published var fixProgress: Double?
    @Published var fixProgressText = ""
    @Published var fixErrors: [String: String] = [:]
    @Published var fixed: Set<String> = []
    @Published var showTimeMachineHelp = false

    private var stop = StopFlag()

    func start(with newPaths: [String]) {
        stage = .list
        report = nil
        outcome = nil
        paths = []
        add(newPaths)
    }

    func add(_ newPaths: [String]) {
        for path in newPaths where !paths.contains(path) { paths.append(path) }
        check()
    }

    func remove(_ path: String) {
        paths.removeAll { $0 == path }
        check()
    }

    /// Looks at the items (where they live, sizes, whether they may be
    /// deleted) without touching them.
    func check() {
        guard !paths.isEmpty else {
            plan = nil
            return
        }
        checking = true
        let paths = self.paths
        Task.detached(priority: .userInitiated) {
            let plan = Services.shredder(ShredOptions(), inspector: Services.inspector()).plan(paths: paths)
            await MainActor.run {
                guard self.paths == paths else { return }
                self.plan = plan
                self.checking = false
            }
        }
    }

    func shred() {
        guard let plan, plan.itemCount > 0 else { return }
        stage = .running
        progress = 0
        progressText = "Deleting…"
        fixErrors = [:]
        fixed = []
        stop = StopFlag()
        let stop = self.stop
        let throttle = Throttle()
        Task.detached(priority: .userInitiated) {
            let inspector = Services.inspector()
            let shredder = Services.shredder(ShredOptions(), inspector: inspector)
            let report = shredder.execute(plan, progress: { p in
                guard throttle.allow() else { return }
                Task { @MainActor in
                    self.progress = p.fraction
                    self.progressText = "Deleting… \(p.itemsDone) of \(p.itemsTotal)"
                }
            }, isCancelled: { stop.isSet })
            await MainActor.run { self.progressText = "Removing traces macOS kept of these files…" }
            let names = report.items.filter(\.succeeded).map { POSIX.lastComponent(of: $0.path) }
            let traces = TraceRegistry.cleanAfterShred(names: names, user: Services.user, inspector: inspector)
            let outcome = PlainOutcome.from(report)
            await MainActor.run {
                self.report = report
                self.outcome = outcome
                self.tracesCleaned = traces.filter { $0.module != "quicklook" && $0.blocked == nil }
                    .reduce(0) { $0 + $1.count }
                self.stage = .result
                self.paths = []
                self.plan = nil
            }
        }
    }

    func stopRunning() { stop.set() }

    var remainingFixes: [FixItem] {
        (outcome?.fixes ?? []).filter { !fixed.contains($0.id) }
    }

    /// Green when nothing is left to fix (from the start, or after fixes).
    var headline: (good: Bool, title: String, subtitle: String) {
        guard let outcome else { return (false, "", "") }
        if outcome.allGood { return (true, outcome.title, outcome.subtitle) }
        if remainingFixes.isEmpty && !fixed.isEmpty {
            return (true, "Done. Everything is fixed.", "These files can't be recovered.")
        }
        return (false, outcome.title, outcome.subtitle)
    }

    func perform(_ fix: FixItem, router: Router) {
        fixErrors[fix.id] = nil
        switch fix.action {
        case .none:
            return
        case .timeMachineHelp:
            showTimeMachineHelp = true
        case .openCloud(let url):
            if let url = URL(string: url) { NSWorkspace.shared.open(url) }
        case .wipeDrive(let bsdName):
            router.path.append(.wipe(bsdName))
        case .purgeSnapshots(let path, let names):
            guard let cli = Services.cliPath else {
                fixErrors[fix.id] = "Part of the app is missing. Reinstall Shredder."
                return
            }
            fixing = fix.id
            fixProgress = nil
            fixProgressText = "Waiting for your password…"
            let job = PrivilegedJob(user: Services.user, action: .purgeSnapshots(path: path, names: names))
            Task.detached {
                let outcome = Result { try PrivilegedRunner.run(job, cli: cli, onProgress: { _ in }, isCancelled: { false }) }
                await MainActor.run { self.finishFix(fix, outcome.map { $0.ok ? nil : $0.message }) }
            }
        case .wipeFreeSpace(let mountPoint):
            fixing = fix.id
            fixProgress = 0
            fixProgressText = "Erasing leftovers…"
            stop = StopFlag()
            let stop = self.stop
            let throttle = Throttle(0.25)
            Task.detached {
                let outcome = Result { () -> String? in
                    let volume = try Services.inspector().volume(forPath: mountPoint)
                    let report = try FreeSpaceWiper().wipe(volume, progress: { p in
                        guard throttle.allow() else { return }
                        Task { @MainActor in
                            self.fixProgress = p.fraction
                            self.fixProgressText = p.phase == .filling
                                ? "Erasing leftovers… \(Int(p.fraction * 100))%" : "Finishing up…"
                        }
                    }, isCancelled: { stop.isSet })
                    return report.cancelled ? "Stopped before finishing." : nil
                }
                await MainActor.run { self.finishFix(fix, outcome) }
            }
        }
    }

    private func finishFix(_ fix: FixItem, _ outcome: Result<String?, Error>) {
        fixing = nil
        switch outcome {
        case .success(nil): fixed.insert(fix.id)
        case .success(let message?): fixErrors[fix.id] = message
        case .failure(let error as ShredError): fixErrors[fix.id] = error.message(showPath: false)
        case .failure(let error): fixErrors[fix.id] = error.localizedDescription
        }
    }

    func finish(router: Router) {
        stage = .list
        report = nil
        outcome = nil
        router.home()
    }
}

struct DeleteFlowView: View {
    @ObservedObject var model: DeleteModel
    @ObservedObject var router: Router
    @State private var confirming = false
    @State private var dropTargeted = false

    var body: some View {
        Group {
            switch model.stage {
            case .list: listView
            case .running: runningView
            case .result: resultView
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .navigationBarBackButtonHidden(model.stage == .running)
        .sheet(isPresented: $model.showTimeMachineHelp) { TimeMachineHelpSheet() }
    }

    // MARK: List

    private var listView: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(spacing: 8) {
                    if model.paths.isEmpty {
                        Text("Drop files or folders here, or add them below.")
                            .foregroundStyle(.secondary).padding(.top, 40)
                    }
                    ForEach(model.paths, id: \.self) { path in
                        ItemRow(path: path, target: model.plan?.targets.first { $0.requestedPath == path },
                                onRemove: { model.remove(path) })
                    }
                }
                .padding(20)
            }
            .background(dropTargeted ? Color.accentColor.opacity(0.06) : .clear)
            .onDrop(of: [.fileURL], isTargeted: $dropTargeted) { providers in
                loadPaths(providers) { model.add($0) }
                return true
            }
            Divider()
            HStack(spacing: 12) {
                Button("Add More…") { model.add(Panels.chooseItems(prompt: "Add")) }
                if model.checking { ProgressView().controlSize(.small) }
                Spacer()
                Text("This can't be undone.").foregroundStyle(.secondary)
                Button("Delete Permanently") { confirming = true }
                    .buttonStyle(.borderedProminent)
                    .tint(.red)
                    .controlSize(.large)
                    .disabled(model.checking || (model.plan?.itemCount ?? 0) == 0)
            }
            .padding(16)
        }
        .confirmationDialog(confirmTitle, isPresented: $confirming) {
            Button("Delete Permanently", role: .destructive) { model.shred() }
        } message: {
            Text("They will be destroyed and can't be recovered.")
        }
    }

    private var confirmTitle: String {
        let count = model.plan?.actionableTargets.count ?? 0
        return count == 1 ? "Delete this item permanently?" : "Delete these \(count) items permanently?"
    }

    // MARK: Running

    private var runningView: some View {
        VStack(spacing: 18) {
            Spacer()
            ProgressView(value: model.progress).frame(maxWidth: 420)
            Text(model.progressText).foregroundStyle(.secondary)
            Button("Stop") { model.stopRunning() }
            Spacer()
        }
        .padding(32)
    }

    // MARK: Result

    private var resultView: some View {
        let fixes = model.remainingFixes
        let headline = model.headline
        return ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                HStack(alignment: .top, spacing: 14) {
                    Image(systemName: headline.good ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                        .font(.system(size: 40))
                        .foregroundStyle(headline.good ? .green : .orange)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(headline.title).font(.title2.weight(.semibold))
                        Text(headline.subtitle).foregroundStyle(.secondary)
                        if model.tracesCleaned > 0 {
                            Text("Also removed \(model.tracesCleaned) trace(s) macOS kept of these files.")
                                .font(.callout).foregroundStyle(.secondary)
                        }
                    }
                }
                if !fixes.isEmpty {
                    Text("Things to fix").font(.headline)
                    ForEach(fixes.prefix(12)) { fix in
                        FixRow(fix: fix, model: model, router: router)
                    }
                    if fixes.count > 12 {
                        Text("…and \(fixes.count - 12) more (see Details).").font(.caption).foregroundStyle(.secondary)
                    }
                }
                if let report = model.report {
                    DisclosureGroup("Details") { ReportDetails(report: report) }
                        .font(.callout)
                }
                HStack {
                    Spacer()
                    Button("Delete More Files") {
                        model.stage = .list
                        model.report = nil
                        model.outcome = nil
                    }
                    Button("Done") { model.finish(router: router) }
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                        .disabled(model.fixing != nil)
                }
            }
            .padding(28)
        }
    }
}

struct ItemRow: View {
    let path: String
    let target: ShredTarget?
    let onRemove: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Image(nsImage: NSWorkspace.shared.icon(forFile: path))
                .resizable().frame(width: 32, height: 32)
            VStack(alignment: .leading, spacing: 2) {
                Text(POSIX.lastComponent(of: path)).lineLimit(1)
                if let refusal = target?.refusal {
                    Text("Won't be deleted: \(refusal)").font(.caption).foregroundStyle(.orange).lineLimit(2)
                } else if let target {
                    Text(sizeText(target)).font(.caption).foregroundStyle(.secondary)
                } else {
                    Text(" ").font(.caption)
                }
            }
            Spacer()
            Button(action: onRemove) { Image(systemName: "xmark.circle.fill") }
                .buttonStyle(.plain).foregroundStyle(.secondary).help("Remove from the list")
        }
        .padding(10)
        .background(Color.secondary.opacity(0.06), in: RoundedRectangle(cornerRadius: 10))
    }

    private func sizeText(_ target: ShredTarget) -> String {
        let size = Panels.bytes(target.totalBytes)
        return target.fileCount == 1 ? size : "\(target.fileCount) files, \(size)"
    }
}

struct FixRow: View {
    let fix: FixItem
    @ObservedObject var model: DeleteModel
    @ObservedObject var router: Router

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                Text(fix.text).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 12)
                if let title = fix.buttonTitle, model.fixing != fix.id {
                    Button(title) { model.perform(fix, router: router) }
                        .disabled(model.fixing != nil)
                }
            }
            if model.fixing == fix.id {
                HStack {
                    if let progress = model.fixProgress {
                        ProgressView(value: progress)
                    } else {
                        ProgressView().controlSize(.small)
                    }
                    Text(model.fixProgressText).font(.caption).foregroundStyle(.secondary)
                    if case .wipeFreeSpace = fix.action {
                        Button("Stop") { model.stopRunning() }
                    }
                }
            }
            if let error = model.fixErrors[fix.id] {
                Text(error).font(.caption).foregroundStyle(.red)
            }
        }
        .padding(12)
        .background(Color.orange.opacity(0.07), in: RoundedRectangle(cornerRadius: 10))
    }
}

/// The technical picture, for anyone who wants it.
struct ReportDetails: View {
    let report: ShredReport

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(Array(report.targets.enumerated()), id: \.offset) { _, target in
                VStack(alignment: .leading, spacing: 3) {
                    Text(POSIX.lastComponent(of: target.path)).font(.callout.weight(.semibold))
                    if let summary = target.volumeSummary { Text(summary).font(.caption).foregroundStyle(.secondary) }
                    Text("Level: \(target.assurance.level.label). \(target.assurance.basis)").font(.caption)
                    ForEach(target.assurance.residualRisks, id: \.self) { Text("• \($0)").font(.caption) }
                }
            }
            Text("\(report.succeededCount) item(s) deleted, \(Panels.bytes(report.bytesOverwritten)) overwritten.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .padding(.top, 6)
        .textSelection(.enabled)
    }
}

struct TimeMachineHelpSheet: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Copies in Time Machine backups").font(.title2.weight(.semibold))
            Text("Time Machine keeps copies of your files and can't remove a single file from a backup, only whole backups. You have two choices:")
                .fixedSize(horizontal: false, vertical: true)
            VStack(alignment: .leading, spacing: 10) {
                Text("**If you don't need your old backups:** erase the backup disk in Disk Utility, then set up Time Machine again with “Encrypt backups” turned on.")
                Text("**To keep other backups:** connect the backup disk, open Disk Utility, select the backup disk, choose View › Show APFS Snapshots, and delete the backups made after you created these files.")
            }
            .fixedSize(horizontal: false, vertical: true)
            Text("If your backup disk is encrypted, its copies are unreadable without its password.")
                .font(.callout).foregroundStyle(.secondary)
            HStack {
                Button("Open Disk Utility") {
                    NSWorkspace.shared.open(URL(fileURLWithPath: "/System/Applications/Utilities/Disk Utility.app"))
                }
                Spacer()
                Button("OK") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(24)
        .frame(width: 500)
    }
}
