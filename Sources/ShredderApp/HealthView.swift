import ShredKit
import SwiftUI

@MainActor
final class HealthModel: ObservableObject {
    @Published var items: [EncryptionGuard.Item] = []
    @Published var fullDiskAccess = true
    @Published var loading = false

    func refresh() {
        loading = true
        Task.detached {
            let items = EncryptionGuard.check(inspector: Services.inspector(), user: Services.user)
            let access = FullDiskAccess.granted(home: Services.user.homeDirectory)
            await MainActor.run {
                self.items = items
                self.fullDiskAccess = access
                self.loading = false
            }
        }
    }
}

struct HealthView: View {
    @StateObject private var model = HealthModel()

    var chip: String {
        switch Services.hardware.chip {
        case .appleSilicon: return "Apple silicon: internal storage is encrypted in hardware, so deleted data can't be carved from it"
        case .intelT2: return "Intel with T2 chip: internal storage is encrypted in hardware, so deleted data can't be carved from it"
        case .intel: return "Intel without T2: deleted data on the internal SSD is protected only by FileVault"
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                PageHeader(title: "Health Check",
                           subtitle: "Encryption turns every later deletion into a safe one: leftovers are ciphertext. These are the places that must be encrypted.")
                if model.loading { ProgressView() }
                Card {
                    Label(chip, systemImage: "cpu").font(.callout)
                    Label(model.fullDiskAccess ? "Shredder has Full Disk Access"
                                               : "Shredder doesn't have Full Disk Access: some traces can't be checked",
                          systemImage: model.fullDiskAccess ? "checkmark.circle" : "exclamationmark.circle")
                        .foregroundStyle(model.fullDiskAccess ? Color.green : Color.orange)
                    if !model.fullDiskAccess {
                        Button("Open Privacy Settings") { Panels.openFullDiskAccessSettings() }
                    }
                }
                ForEach(Array(model.items.enumerated()), id: \.offset) { _, item in
                    Card {
                        HStack(alignment: .top) {
                            Image(systemName: symbol(item.encrypted)).font(.title2).foregroundStyle(color(item.encrypted))
                            VStack(alignment: .leading, spacing: 4) {
                                Text(item.name).font(.headline)
                                Text(item.detail).font(.callout)
                                if let advice = item.advice {
                                    Text(advice).font(.callout).foregroundStyle(.secondary)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                        }
                    }
                }
                Card {
                    Text("What no tool can promise").font(.headline)
                    Text("Single files on unencrypted flash (USB sticks, SD cards, external SSDs) can't be guaranteed gone: the drive keeps spare cells software can't reach. For those drives, only physical destruction is 100%. Keep future files in a container instead.")
                        .font(.callout).fixedSize(horizontal: false, vertical: true)
                    ForEach(TraceRegistry.unreachable, id: \.self) { Text("• \($0)").font(.caption) }
                }
                Button("Check Again") { model.refresh() }
            }
            .padding(24)
        }
        .onAppear { model.refresh() }
    }

    private func symbol(_ encrypted: Bool?) -> String {
        switch encrypted {
        case true?: return "lock.fill"
        case false?: return "lock.open.fill"
        case nil: return "questionmark.circle"
        }
    }

    private func color(_ encrypted: Bool?) -> Color {
        switch encrypted {
        case true?: return .green
        case false?: return .red
        case nil: return .orange
        }
    }
}
