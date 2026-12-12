import ShredKit
import SwiftUI

@MainActor
final class TracesModel: ObservableObject {
    @Published var selected: Set<String> = Set(TraceRegistry.defaults.map(\.id))
    @Published var scans: [String: TraceResult] = [:]
    @Published var cleaned: [TraceResult] = []
    @Published var namesText = ""
    @Published var everything = false
    @Published var busy: String?
    @Published var error: String?
    @Published var fullDiskAccess = true

    var names: [String] {
        namesText.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    private func context() -> TraceContext {
        let inspector = Services.inspector()
        return TraceContext(user: Services.user, names: names, everything: everything,
                            shredder: Services.shredder(ShredOptions(), inspector: inspector), inspector: inspector)
    }

    func scan() {
        busy = "Looking…"
        let context = self.context()
        Task.detached {
            var results: [String: TraceResult] = [:]
            for module in TraceRegistry.all where !module.needsAdmin {
                results[module.id] = module.scan(context)
            }
            let access = FullDiskAccess.granted(home: Services.user.homeDirectory)
            await MainActor.run {
                self.scans = results
                self.fullDiskAccess = access
                self.busy = nil
            }
        }
    }

    func clean() {
        let modules = TraceRegistry.all.filter { selected.contains($0.id) }
        let userModules = modules.filter { !$0.needsAdmin }
        let adminModules = modules.filter(\.needsAdmin)
        busy = "Cleaning…"
        cleaned = []
        error = nil
        let context = self.context()
        let names = self.names
        let everything = self.everything
        let cli = Services.cliPath
        Task.detached {
            var results = userModules.map { $0.clean(context) }
            if !adminModules.isEmpty, let cli {
                await MainActor.run { self.busy = "Waiting for the administrator password…" }
                let job = PrivilegedJob(user: Services.user,
                                        action: .traces(modules: adminModules.map(\.id), names: names, everything: everything))
                do {
                    let result = try PrivilegedRunner.run(job, cli: cli, onProgress: { _ in }, isCancelled: { false })
                    results.append(TraceResult(module: "admin", title: "Admin steps", count: 0,
                                               detail: result.details.joined(separator: "\n"),
                                               errors: result.ok ? [] : [result.message]))
                } catch {
                    results.append(TraceResult(module: "admin", title: "Admin steps", count: 0, detail: "",
                                               errors: [(error as? ShredError)?.message(showPath: false) ?? error.localizedDescription]))
                }
            }
            await MainActor.run {
                self.cleaned = results
                self.busy = nil
                self.scan()
            }
        }
    }
}

struct TracesView: View {
    @StateObject private var model = TracesModel()
    @State private var confirming = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                PageHeader(title: "Traces",
                           subtitle: "macOS and apps remember files after they're gone: thumbnails, recent-items lists, download history. This reduces those traces; no tool can promise to remove them everywhere.")
                if !model.fullDiskAccess {
                    HStack {
                        Banner(kind: .warning, text: "Some places need Full Disk Access for Shredder.")
                        Button("Open Settings") { Panels.openFullDiskAccessSettings() }
                    }
                }
                if let error = model.error { Banner(kind: .error, text: error) }
                if let busy = model.busy { ProgressCard(title: busy, detail: "", fraction: nil, onStop: nil) }

                Card {
                    Text("Files to look for in histories").font(.headline)
                    Text("One file name per line. Browser and Terminal history are only searched for these names.")
                        .font(.caption).foregroundStyle(.secondary)
                    TextEditor(text: $model.namesText).font(.body.monospaced()).frame(height: 60)
                        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(.quaternary))
                    Toggle("Clear whole histories instead (not just these names)", isOn: $model.everything)
                }

                ForEach(TraceRegistry.all, id: \.id) { module in
                    TraceRow(module: module, scan: model.scans[module.id],
                             isOn: Binding(get: { model.selected.contains(module.id) },
                                           set: { on in
                                               if on { model.selected.insert(module.id) } else { model.selected.remove(module.id) }
                                           }))
                }

                HStack {
                    Button("Scan Again") { model.scan() }
                    Spacer()
                    Button("Clean Selected…") { confirming = true }
                        .buttonStyle(.borderedProminent)
                        .disabled(model.selected.isEmpty || model.busy != nil)
                }

                if !model.cleaned.isEmpty {
                    Card {
                        Text("Cleaned").font(.headline)
                        ForEach(Array(model.cleaned.enumerated()), id: \.offset) { _, result in
                            VStack(alignment: .leading, spacing: 2) {
                                Text(result.title).font(.callout.weight(.semibold))
                                Text(result.blocked ?? result.detail).font(.caption)
                                ForEach(result.errors, id: \.self) { Text("Problem: \($0)").font(.caption).foregroundStyle(.red) }
                            }
                        }
                        Divider()
                        Text("Out of this tool's reach:").font(.callout.weight(.semibold))
                        ForEach(TraceRegistry.unreachable, id: \.self) { Text("• \($0)").font(.caption) }
                    }
                }
            }
            .padding(24)
        }
        .onAppear { model.scan() }
        .confirmationDialog("Clean the selected traces?", isPresented: $confirming) {
            Button("Clean", role: .destructive) { model.clean() }
        } message: {
            Text("Recent-items lists, histories and caches can't be restored afterwards.")
        }
    }
}

struct TraceRow: View {
    let module: TraceModule
    let scan: TraceResult?
    @Binding var isOn: Bool

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Toggle("", isOn: $isOn).labelsHidden()
            VStack(alignment: .leading, spacing: 3) {
                HStack {
                    Text(module.title).font(.headline)
                    if module.needsAdmin { Text("admin").font(.caption2).padding(.horizontal, 5).background(.quaternary, in: Capsule()) }
                    if module.optIn { Text("opt-in").font(.caption2).padding(.horizontal, 5).background(.quaternary, in: Capsule()) }
                }
                Text(module.explanation).font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if let scan {
                    Text(scan.blocked ?? scan.detail).font(.caption)
                        .foregroundStyle(scan.blocked != nil ? .orange : (scan.count > 0 ? .primary : .secondary))
                }
            }
            Spacer()
        }
        .padding(.vertical, 4)
    }
}
