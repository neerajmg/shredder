import AppKit
import ShredKit
import SwiftUI

@MainActor
final class WipeModel: ObservableObject {
    enum Stage: Equatable { case choose, confirm, running, result }
    enum Setup: String { case encrypted, everywhere }

    @Published var stage: Stage = .choose
    @Published var drives: [DriveInfo] = []
    @Published var loading = false
    @Published var selected: DriveInfo?
    // Confirm screen
    @Published var setup: Setup = .encrypted
    @Published var newName = ""
    @Published var password = ""
    @Published var passwordAgain = ""
    // Running
    @Published var progress = 0.0
    @Published var progressText = ""
    @Published var timeLeft: String?
    // Result
    @Published var result: JobResult?
    @Published var formattedAs: Setup?
    @Published var error: String?

    private var stop = StopFlag()
    private var started: Date?
    private var observers: [NSObjectProtocol] = []

    init() {
        // Refresh the list when drives are plugged in or ejected.
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in
                    if self?.stage == .choose { self?.refresh() }
                }
            })
        }
    }

    static var showDiskImages: Bool {
        #if DEBUG
        return ProcessInfo.processInfo.environment["SHREDDER_SHOW_DISK_IMAGES"] != nil
        #else
        return false
        #endif
    }

    func refresh(preselect: String? = nil) {
        loading = true
        let images = Self.showDiskImages
        Task.detached {
            let drives = DriveEnumerator.list(includeDiskImages: images, inspector: Services.inspector())
                .filter { !$0.identity.isInternal || $0.identity.isDiskImage }
            await MainActor.run {
                self.drives = drives
                self.loading = false
                if let preselect, let drive = drives.first(where: { $0.identity.bsdName == preselect }), drive.refusal == nil {
                    self.choose(drive)
                }
            }
        }
    }

    func choose(_ drive: DriveInfo) {
        selected = drive
        newName = drive.volumes.compactMap(\.name).first ?? "Untitled"
        password = ""
        passwordAgain = ""
        setup = .encrypted
        stage = .confirm
    }

    var canErase: Bool {
        guard !newName.trimmingCharacters(in: .whitespaces).isEmpty else { return false }
        return setup == .everywhere || (password.count >= 8 && password == passwordAgain)
    }

    var passwordHint: String? {
        guard setup == .encrypted else { return nil }
        if password.isEmpty { return nil }
        if password.count < 8 { return "Use at least 8 characters." }
        if !passwordAgain.isEmpty && password != passwordAgain { return "The passwords don't match." }
        return nil
    }

    func erase() {
        guard let drive = selected, let cli = Services.cliPath else {
            error = "Part of the app is missing. Reinstall Shredder."
            return
        }
        stage = .running
        progress = 0
        progressText = "Waiting for your password…"
        timeLeft = nil
        result = nil
        error = nil
        started = nil
        stop = StopFlag()
        let stop = self.stop
        let setup = self.setup
        let name = newName.trimmingCharacters(in: .whitespaces)
        let passphrase = setup == .encrypted ? password : nil
        password = ""
        passwordAgain = ""
        let settings = DriveWipeSettings(passes: nil, verify: .sample, encryptedSinceFirstUse: false,
                                         declaredRotational: false, allowDiskImages: drive.identity.isDiskImage)
        let job = PrivilegedJob(user: Services.user, action: .wipeDrive(identity: drive.identity, settings: settings))
        Task.detached {
            var outcome = Result {
                try PrivilegedRunner.run(job, cli: cli, onProgress: { p in
                    Task { @MainActor in self.update(p) }
                }, isCancelled: { stop.isSet })
            }
            var formatted: Setup?
            // Formatting runs as you, so the password never touches disk.
            if case .success(var result) = outcome, result.ok {
                await MainActor.run {
                    self.progressText = "Setting up the drive"
                    self.timeLeft = nil
                }
                do {
                    try DriveWiper(inspector: Services.inspector()).reformat(
                        drive.identity, as: setup == .encrypted ? .apfsEncrypted : .exfat, name: name,
                        passphrase: passphrase, allowDiskImages: settings.allowDiskImages)
                    formatted = setup
                } catch {
                    result.details.append("Erased, but setting it up failed: \((error as? ShredError)?.message(showPath: false) ?? error.localizedDescription). Use Disk Utility to format it.")
                }
                outcome = .success(result)
            }
            await MainActor.run {
                self.formattedAs = formatted
                switch outcome {
                case .success(let result): self.result = result
                case .failure(let error as ShredError): self.error = error.message(showPath: false)
                case .failure(let error): self.error = error.localizedDescription
                }
                self.stage = .result
            }
        }
    }

    private func update(_ progress: JobProgress) {
        self.progress = progress.fraction
        progressText = progress.message
        if started == nil && progress.fraction > 0.02 { started = Date() }
        guard let started, progress.fraction > 0.05, progress.fraction < 0.99 else { return }
        let elapsed = Date().timeIntervalSince(started)
        let remaining = elapsed * (1 - progress.fraction) / max(progress.fraction - 0.02, 0.01)
        let formatter = DateComponentsFormatter()
        formatter.unitsStyle = .short
        formatter.allowedUnits = remaining > 3600 ? [.hour, .minute] : [.minute]
        formatter.maximumUnitCount = 2
        timeLeft = remaining < 60 ? "less than a minute left" : "about \(formatter.string(from: remaining) ?? "") left"
    }

    func stopRunning() { stop.set() }

    func reset() {
        stage = .choose
        selected = nil
        result = nil
        error = nil
        refresh()
    }
}

struct WipeFlowView: View {
    @ObservedObject var model: WipeModel
    @ObservedObject var router: Router
    let preselected: String?
    @State private var confirming = false

    var body: some View {
        Group {
            switch model.stage {
            case .choose: chooseView
            case .confirm: confirmView
            case .running: runningView
            case .result: resultView
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .navigationBarBackButtonHidden(model.stage == .running)
        // Runs on first appearance and whenever another drive is preselected.
        .task(id: preselected ?? "") {
            if model.stage != .running {
                model.stage = .choose
                model.refresh(preselect: preselected)
            }
        }
    }

    // MARK: Choose

    private var chooseView: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text("Choose the drive to erase").font(.title2.weight(.semibold))
                if model.loading && model.drives.isEmpty {
                    ProgressView().frame(maxWidth: .infinity).padding(.top, 30)
                } else if model.drives.isEmpty {
                    VStack(spacing: 10) {
                        Image(systemName: "externaldrive.badge.plus").font(.system(size: 40, weight: .light))
                            .foregroundStyle(.secondary)
                        Text("Connect the drive you want to erase.").font(.headline)
                        Text("It will show up here.").foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity).padding(.top, 40)
                }
                ForEach(model.drives, id: \.identity.bsdName) { drive in
                    DriveCard(drive: drive) { model.choose(drive) }
                }
                Text("Your Mac's own disk is never shown here. To erase this Mac itself, use System Settings › General › Transfer or Reset › Erase All Content and Settings.")
                    .font(.caption).foregroundStyle(.secondary).padding(.top, 8)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(24)
        }
    }

    // MARK: Confirm

    private var confirmView: some View {
        let drive = model.selected
        return ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Erase “\(drive.map(friendlyName) ?? "")”?").font(.title2.weight(.semibold))
                    Text("Everything on this drive (\(Panels.bytes(drive?.identity.mediaSize ?? 0))) will be destroyed and can't be recovered.")
                        .foregroundStyle(.secondary)
                }
                if drive?.isTimeMachineDisk == true {
                    Banner(kind: .warning, text: "This is your Time Machine backup disk. Erasing it deletes all your backups.")
                }
                VStack(alignment: .leading, spacing: 10) {
                    Text("When it's done, set it up as:").font(.headline)
                    Picker("", selection: $model.setup) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Encrypted (recommended)")
                            Text("Works with Macs. Anything you delete from it later stays unrecoverable.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        .tag(WipeModel.Setup.encrypted)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Works with Windows and Mac")
                            Text("Not encrypted.").font(.caption).foregroundStyle(.secondary)
                        }
                        .tag(WipeModel.Setup.everywhere)
                    }
                    .pickerStyle(.radioGroup)
                    .labelsHidden()
                }
                Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 8) {
                    GridRow {
                        Text("Drive name")
                        TextField("Name", text: $model.newName).frame(maxWidth: 260)
                    }
                    if model.setup == .encrypted {
                        GridRow {
                            Text("Password")
                            SecureField("At least 8 characters", text: $model.password).frame(maxWidth: 260)
                        }
                        GridRow {
                            Text("Again")
                            SecureField("Type it again", text: $model.passwordAgain).frame(maxWidth: 260)
                        }
                    }
                }
                if let hint = model.passwordHint {
                    Text(hint).font(.caption).foregroundStyle(.orange)
                } else if model.setup == .encrypted {
                    Text("Keep this password safe: without it, nothing on the drive can be opened.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                HStack {
                    Button("Back") { model.reset() }
                    Spacer()
                    Text("You'll be asked for your Mac password.").font(.caption).foregroundStyle(.secondary)
                    Button("Erase Drive") { confirming = true }
                        .buttonStyle(.borderedProminent)
                        .tint(.red)
                        .controlSize(.large)
                        .disabled(!model.canErase)
                }
            }
            .padding(28)
        }
        .confirmationDialog("Erase “\(drive.map(friendlyName) ?? "")”?", isPresented: $confirming) {
            Button("Erase Drive", role: .destructive) { model.erase() }
        } message: {
            Text("Everything on it will be lost forever.")
        }
    }

    // MARK: Running

    private var runningView: some View {
        VStack(spacing: 16) {
            Spacer()
            Text("Erasing “\(model.selected.map(friendlyName) ?? "")”").font(.title2.weight(.semibold))
            ProgressView(value: model.progress).frame(maxWidth: 440)
            HStack(spacing: 6) {
                Text(model.progressText)
                if let timeLeft = model.timeLeft { Text("· \(timeLeft)") }
            }
            .foregroundStyle(.secondary)
            Text("Keep the drive connected until this finishes.").font(.caption).foregroundStyle(.secondary)
            Button("Stop") { model.stopRunning() }
            Spacer()
        }
        .padding(32)
    }

    // MARK: Result

    private var resultView: some View {
        let good = model.result?.ok == true
        let level = model.result?.assurance?.level
        return ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack(alignment: .top, spacing: 14) {
                    Image(systemName: good ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                        .font(.system(size: 40))
                        .foregroundStyle(good ? .green : .orange)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(title(good: good)).font(.title2.weight(.semibold))
                        if good {
                            Text(level == .certain ? "Not even with forensic tools." : "Only a specialised lab could try.")
                                .foregroundStyle(.secondary)
                            if let formatted = model.formattedAs {
                                Text(formatted == .encrypted
                                     ? "It's ready to use, encrypted with your password."
                                     : "It's ready to use with Windows and Mac.")
                            }
                        } else if let error = model.error {
                            Text(error).foregroundStyle(.secondary)
                        } else if let result = model.result {
                            Text(result.cancelled ? "Part of the drive may still hold data. Erase it again to finish."
                                                  : result.message)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                if let result = model.result {
                    DisclosureGroup("Details") {
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(result.details, id: \.self) { Text($0).font(.caption) }
                            if let assurance = result.assurance {
                                Text("Level: \(assurance.level.label). \(assurance.basis)").font(.caption)
                                ForEach(assurance.residualRisks, id: \.self) { Text("• \($0)").font(.caption) }
                            }
                        }
                        .padding(.top, 6)
                        .textSelection(.enabled)
                    }
                    .font(.callout)
                }
                HStack {
                    Spacer()
                    Button("Erase Another Drive") { model.reset() }
                    Button("Done") {
                        model.reset()
                        router.home()
                    }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                }
            }
            .padding(28)
        }
    }

    private func title(good: Bool) -> String {
        if good { return "Done. Nothing on this drive can be recovered." }
        if model.result?.cancelled == true { return "Stopped." }
        return "The drive wasn't erased."
    }
}

func friendlyName(_ drive: DriveInfo) -> String {
    if let name = drive.volumes.compactMap(\.name).first { return name }
    let model = [drive.identity.vendor, drive.identity.model].compactMap { $0 }.filter { !$0.isEmpty }
        .joined(separator: " ")
    return model.isEmpty ? "External drive" : model
}

func driveKind(_ drive: DriveInfo) -> String {
    let bus = drive.identity.busProtocol ?? ""
    switch drive.media {
    case .rotational: return "Hard disk"
    case .solidState:
        if bus.localizedCaseInsensitiveContains("Secure Digital") { return "Memory card" }
        return drive.identity.isRemovable ? "USB flash drive" : "External SSD"
    case .unknown: return drive.identity.isDiskImage ? "Disk image" : "External drive"
    }
}

struct DriveCard: View {
    let drive: DriveInfo
    let onChoose: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: onChoose) {
            HStack(spacing: 14) {
                Image(systemName: drive.media == .rotational ? "externaldrive.fill" : "externaldrive")
                    .font(.system(size: 30, weight: .light))
                    .foregroundStyle(drive.refusal == nil ? Color.accentColor : .secondary)
                    .frame(width: 40)
                VStack(alignment: .leading, spacing: 3) {
                    Text(friendlyName(drive)).font(.headline)
                    Text("\(driveKind(drive)) · \(Panels.bytes(drive.identity.mediaSize))")
                        .font(.callout).foregroundStyle(.secondary)
                    if let refusal = drive.refusal {
                        Text(refusal).font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                    } else if drive.isTimeMachineDisk {
                        Text("Your Time Machine backup disk").font(.caption).foregroundStyle(.orange)
                    }
                }
                Spacer()
                if drive.refusal == nil {
                    Image(systemName: "chevron.right").foregroundStyle(.secondary)
                }
            }
            .padding(14)
            .background(RoundedRectangle(cornerRadius: 12)
                .fill(hovering && drive.refusal == nil ? Color.accentColor.opacity(0.08) : Color.secondary.opacity(0.06)))
            .contentShape(RoundedRectangle(cornerRadius: 12))
        }
        .buttonStyle(.plain)
        .disabled(drive.refusal != nil)
        .onHover { hovering = $0 }
    }
}
