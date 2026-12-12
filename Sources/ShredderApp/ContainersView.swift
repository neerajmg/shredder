import AppKit
import ShredKit
import SwiftUI

@MainActor
final class ContainersModel: ObservableObject {
    @Published var containers: [ContainerStatus] = []
    @Published var busy: String?
    @Published var message: (kind: Banner.Kind, text: String)?
    @Published var destroyed: ContainerDestroyReport?
    @Published var keyFolderExcluded = true

    let store = ContainerStore(user: Services.user, hardware: Services.hardware)

    func refresh() {
        let store = self.store
        Task.detached {
            let list = store.list()
            let excluded = POSIX.exists(store.directory) ? store.isExcludedFromBackups() : true
            await MainActor.run {
                self.containers = list
                self.keyFolderExcluded = excluded
            }
        }
    }

    private func run(_ label: String, _ work: @escaping @Sendable (ContainerStore) throws -> String?) {
        busy = label
        message = nil
        let store = self.store
        Task.detached {
            let outcome = Result { try work(store) }
            await MainActor.run {
                self.busy = nil
                switch outcome {
                case .success(let text?): self.message = (.success, text)
                case .success(nil): break
                case .failure(let error as ShredError): self.message = (.error, error.message(showPath: false))
                case .failure(let error): self.message = (.error, error.localizedDescription)
                }
                self.refresh()
            }
        }
    }

    func create(name: String, folder: String, size: Int64) {
        run("Creating an encrypted container…") { store in
            let record = try store.create(name: name, in: folder, size: size)
            return "Created \(record.name). Its key is stored only on this Mac."
        }
    }

    func open(_ record: ContainerRecord) {
        run("Opening…") { store in
            let mount = try store.open(record)
            NSWorkspace.shared.open(URL(fileURLWithPath: mount))
            return nil
        }
    }

    func close(_ record: ContainerRecord) {
        run("Closing…") { store in
            try store.close(record)
            return nil
        }
    }

    func moveIn(_ paths: [String], to record: ContainerRecord) {
        guard !paths.isEmpty else { return }
        run("Copying and checking…") { store in
            let outcome = try store.copyIn(paths, to: record, safety: Services.user.safetyGuard())
            guard !outcome.verified.isEmpty else {
                throw ShredError.aborted(outcome.problems.joined(separator: "; "))
            }
            let shredder = Services.shredder(ShredOptions(), inspector: Services.inspector())
            let report = shredder.execute(shredder.plan(paths: outcome.verified))
            var text = "Moved \(outcome.verified.count) item(s) into \(record.name). Originals shredded (\(report.overallLevel?.label ?? "-"))."
            if !outcome.problems.isEmpty { text += " Skipped: " + outcome.problems.joined(separator: "; ") }
            return text
        }
    }

    func destroy(_ record: ContainerRecord) {
        busy = "Destroying…"
        message = nil
        let store = self.store
        Task.detached {
            let outcome = Result {
                try store.destroy(record, purgeSnapshots: false) { imagePath in
                    let shredder = Services.shredder(ShredOptions(), inspector: Services.inspector())
                    _ = shredder.execute(shredder.plan(paths: [imagePath]))
                    return !POSIX.exists(imagePath)
                }
            }
            await MainActor.run {
                self.busy = nil
                switch outcome {
                case .success(let report): self.destroyed = report
                case .failure(let error as ShredError): self.message = (.error, error.message(showPath: false))
                case .failure(let error): self.message = (.error, error.localizedDescription)
                }
                self.refresh()
            }
        }
    }

    /// Purges local snapshots that still hold a destroyed container's key.
    func purgeKeySnapshots(_ names: [String]) {
        guard let cli = Services.cliPath else { return }
        busy = "Waiting for the administrator password…"
        let job = PrivilegedJob(user: Services.user, action: .purgeSnapshots(path: store.directory, names: names))
        Task.detached {
            let outcome = Result { try PrivilegedRunner.run(job, cli: cli, onProgress: { _ in }, isCancelled: { false }) }
            await MainActor.run {
                self.busy = nil
                switch outcome {
                case .success(let result):
                    self.message = (result.ok ? .success : .warning,
                                    ([result.message] + result.details).joined(separator: "\n"))
                    if result.ok, var report = self.destroyed {
                        report.snapshotsRemaining = []
                        self.destroyed = report
                    }
                case .failure(let error as ShredError): self.message = (.error, error.message(showPath: false))
                case .failure(let error): self.message = (.error, error.localizedDescription)
                }
            }
        }
    }
}

struct ContainersView: View {
    @StateObject private var model = ContainersModel()
    @State private var creating = false
    @State private var destroying: ContainerRecord?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                PageHeader(title: "Containers",
                           subtitle: "An encrypted container keeps files on any drive (USB stick, SD card, external SSD) with a random key that exists only on this Mac. Destroying the container destroys the key: nothing it ever held can be recovered, anywhere. If this Mac is lost or erased, its containers can't be opened.")
                if !model.keyFolderExcluded {
                    Banner(kind: .warning, text: "The key folder isn't excluded from Time Machine, so backups may hold keys.")
                }
                if let message = model.message { Banner(kind: message.kind, text: message.text) }
                if let busy = model.busy {
                    ProgressCard(title: busy, detail: "", fraction: nil, onStop: nil)
                }
                if let report = model.destroyed {
                    Card {
                        Text("“\(report.name)” destroyed").font(.headline)
                        Text(PlainOutcome.sentence(for: report.assurance.level))
                        DisclosureGroup("Details") { AssuranceDetails(assurance: report.assurance) }
                            .font(.callout)
                        if !report.snapshotsRemaining.isEmpty {
                            Button("Purge \(report.snapshotsRemaining.count) Snapshot(s) Holding the Key…") {
                                model.purgeKeySnapshots(report.snapshotsRemaining)
                            }
                        }
                        Button("Dismiss") { model.destroyed = nil }
                    }
                }
                ForEach(model.containers, id: \.record.id) { status in
                    ContainerRow(status: status,
                                 onOpen: { model.open(status.record) },
                                 onClose: { model.close(status.record) },
                                 onMoveIn: { model.moveIn(Panels.chooseItems(prompt: "Move In"), to: status.record) },
                                 onDestroy: { destroying = status.record })
                }
                if model.containers.isEmpty {
                    Text("No containers yet.").foregroundStyle(.secondary)
                }
                Button("New Container…") { creating = true }
                    .buttonStyle(.borderedProminent)
                    .disabled(model.busy != nil)
            }
            .padding(24)
        }
        .onAppear { model.refresh() }
        .sheet(isPresented: $creating) {
            CreateContainerSheet { name, folder, size in model.create(name: name, folder: folder, size: size) }
        }
        .sheet(item: Binding(get: { destroying.map(IdentifiedRecord.init) }, set: { destroying = $0?.record })) { item in
            DestroyContainerSheet(record: item.record) { model.destroy(item.record) }
        }
    }
}

struct IdentifiedRecord: Identifiable {
    let record: ContainerRecord
    var id: String { record.id }
}

struct ContainerRow: View {
    let status: ContainerStatus
    let onOpen: () -> Void
    let onClose: () -> Void
    let onMoveIn: () -> Void
    let onDestroy: () -> Void

    var body: some View {
        Card {
            HStack {
                Image(systemName: status.isOpen ? "lock.open" : "lock").font(.title2)
                    .foregroundStyle(status.isOpen ? .orange : .green)
                VStack(alignment: .leading) {
                    Text(status.record.name).font(.headline)
                    Text(status.record.imagePath).font(.caption).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle)
                }
                Spacer()
                if !status.imageExists {
                    Text("Drive not connected").font(.caption).foregroundStyle(.secondary)
                } else if status.isOpen {
                    Button("Move Files In…", action: onMoveIn)
                    Button("Close", action: onClose)
                } else {
                    Button("Open", action: onOpen)
                }
                Button("Destroy…", role: .destructive, action: onDestroy)
            }
            if !status.keyPresent {
                Banner(kind: .error, text: "This container's key is missing on this Mac, so it can't be opened.")
            }
        }
    }
}

struct CreateContainerSheet: View {
    let onCreate: (String, String, Int64) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var name = "Private"
    @State private var folder = Services.user.homeDirectory
    @State private var sizeGB = 5.0

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("New Container").font(.title2.weight(.semibold))
            TextField("Name", text: $name)
            HStack {
                Text("Location:")
                Text(folder).lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
                Spacer()
                Button("Choose…") {
                    if let chosen = Panels.chooseItems(directoriesOnly: true, multiple: false, prompt: "Use").first {
                        folder = chosen
                    }
                }
            }
            Text("Put it on the drive where the files should live, for example a USB stick.")
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                Text("Maximum size: \(Int(sizeGB)) GB")
                Slider(value: $sizeGB, in: 1...500, step: 1)
            }
            Text("It only takes up the space its contents need.").font(.caption).foregroundStyle(.secondary)
            Banner(kind: .info, text: "The key is stored only on this Mac. If this Mac is lost or erased, the container can't be opened.")
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                Button("Create") {
                    onCreate(name.trimmingCharacters(in: .whitespaces), folder, Int64(sizeGB) << 30)
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(24)
        .frame(width: 480)
    }
}

struct DestroyContainerSheet: View {
    let record: ContainerRecord
    let onDestroy: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var typed = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Destroy \"\(record.name)\"?").font(.title2.weight(.semibold))
            Text("Its key is deleted. Nothing that was ever in this container can be opened again, by anyone, from any copy.")
            Text("Type the container's name to confirm:")
            TextField(record.name, text: $typed)
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                Button("Destroy", role: .destructive) {
                    onDestroy()
                    dismiss()
                }
                .disabled(typed != record.name)
            }
        }
        .padding(24)
        .frame(width: 440)
    }
}
