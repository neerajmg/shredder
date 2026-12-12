import AppKit
import ShredKit
import SwiftUI

extension AssuranceLevel {
    var color: Color {
        switch self {
        case .certain: return .green
        case .strong: return .blue
        case .weak: return .orange
        }
    }

    var symbol: String {
        switch self {
        case .certain: return "checkmark.seal.fill"
        case .strong: return "shield.lefthalf.filled"
        case .weak: return "exclamationmark.triangle.fill"
        }
    }

    var meaning: String {
        switch self {
        case .certain: return "Recovery would require breaking AES-256, Apple's hardware encryption, or reassembling destroyed chips."
        case .strong: return "Recovery would need lab-grade work, or your password plus chip-level access."
        case .weak: return "Leftovers may be recoverable with forensic tools."
        }
    }
}

struct AssuranceBadge: View {
    let level: AssuranceLevel

    var body: some View {
        Label(level.label, systemImage: level.symbol)
            .font(.callout.weight(.semibold))
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .foregroundStyle(level.color)
            .background(level.color.opacity(0.14), in: Capsule())
            .help(level.meaning)
    }
}

/// Level, why, what could still leak, and how to do better.
struct AssuranceDetails: View {
    let assurance: Assurance
    var hiddenRisks: Set<String> = []
    var hiddenActions: Set<String> = []

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                AssuranceBadge(level: assurance.level)
                if assurance.deviceLevel != assurance.level {
                    Text("The storage alone would be \(assurance.deviceLevel.label).")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Text(assurance.basis).font(.callout).fixedSize(horizontal: false, vertical: true)
            ForEach(assurance.residualRisks.filter { !hiddenRisks.contains($0) }, id: \.self) { risk in
                Label(risk, systemImage: "exclamationmark.circle")
                    .font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            ForEach(assurance.toRaise.filter { !hiddenActions.contains($0) }, id: \.self) { action in
                Label(action, systemImage: "arrow.up.circle")
                    .font(.callout).foregroundStyle(.blue)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

struct ProgressCard: View {
    let title: String
    let detail: String
    let fraction: Double?
    let onStop: (() -> Void)?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(title).font(.headline)
                Spacer()
                if let onStop {
                    Button("Stop", role: .cancel, action: onStop)
                }
            }
            if let fraction {
                ProgressView(value: fraction)
            } else {
                ProgressView().progressViewStyle(.linear)
            }
            Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(2)
        }
        .padding()
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 10))
    }
}

struct Banner: View {
    enum Kind { case info, warning, error, success }
    let kind: Kind
    let text: String

    var body: some View {
        Label(text, systemImage: symbol)
            .font(.callout)
            .foregroundStyle(color)
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(color.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
            .fixedSize(horizontal: false, vertical: true)
    }

    private var symbol: String {
        switch kind {
        case .info: return "info.circle"
        case .warning: return "exclamationmark.triangle"
        case .error: return "xmark.octagon"
        case .success: return "checkmark.circle"
        }
    }

    private var color: Color {
        switch kind {
        case .info: return .secondary
        case .warning: return .orange
        case .error: return .red
        case .success: return .green
        }
    }
}

struct Card<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 10) { content }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.background, in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(.quaternary))
    }
}

struct PageHeader: View {
    let title: String
    let subtitle: String

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.largeTitle.weight(.semibold))
            Text(subtitle).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }
}

enum Panels {
    @MainActor
    static func chooseItems(directoriesOnly: Bool = false, multiple: Bool = true, prompt: String = "Choose") -> [String] {
        let panel = NSOpenPanel()
        panel.canChooseFiles = !directoriesOnly
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = multiple
        panel.treatsFilePackagesAsDirectories = false
        panel.prompt = prompt
        return panel.runModal() == .OK ? panel.urls.map(\.path) : []
    }

    static func bytes(_ count: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: count, countStyle: .file)
    }

    static func openFullDiskAccessSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") {
            NSWorkspace.shared.open(url)
        }
    }
}
