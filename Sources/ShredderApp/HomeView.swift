import SwiftUI
import UniformTypeIdentifiers

struct HomeView: View {
    let onDeleteFiles: () -> Void
    let onDrop: ([String]) -> Void
    let onWipe: () -> Void

    var body: some View {
        VStack(spacing: 28) {
            Spacer()
            VStack(spacing: 6) {
                Text("What do you want to destroy?").font(.title.weight(.semibold))
                Text("Nothing you destroy here can be brought back.").foregroundStyle(.secondary)
            }
            HStack(spacing: 20) {
                ActionCard(symbol: "doc.on.doc", title: "Delete Files",
                           text: "Drop files or folders here, or click to choose them.",
                           acceptsDrops: true, onDrop: onDrop, action: onDeleteFiles)
                ActionCard(symbol: "externaldrive", title: "Wipe a Drive",
                           text: "Erase a USB stick, memory card or external drive completely.",
                           acceptsDrops: false, onDrop: { _ in }, action: onWipe)
            }
            .frame(maxWidth: 640)
            Spacer()
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct ActionCard: View {
    let symbol: String
    let title: String
    let text: String
    let acceptsDrops: Bool
    let onDrop: ([String]) -> Void
    let action: () -> Void
    @State private var hovering = false
    @State private var dropTargeted = false

    var body: some View {
        Button(action: action) {
            VStack(spacing: 14) {
                Image(systemName: symbol)
                    .font(.system(size: 42, weight: .light))
                    .foregroundStyle(Color.accentColor)
                Text(title).font(.title2.weight(.semibold))
                Text(text)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(28)
            .frame(maxWidth: .infinity, minHeight: 220)
            .background(RoundedRectangle(cornerRadius: 16)
                .fill(highlighted ? Color.accentColor.opacity(0.10) : Color.secondary.opacity(0.06)))
            .overlay(RoundedRectangle(cornerRadius: 16)
                .strokeBorder(highlighted ? Color.accentColor : Color.secondary.opacity(0.2),
                              style: StrokeStyle(lineWidth: dropTargeted ? 2 : 1, dash: dropTargeted ? [6] : [])))
            .contentShape(RoundedRectangle(cornerRadius: 16))
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .onDrop(of: acceptsDrops ? [.fileURL] : [], isTargeted: $dropTargeted) { providers in
            loadPaths(providers, then: onDrop)
            return true
        }
    }

    private var highlighted: Bool { hovering || dropTargeted }
}

/// Reads dropped file URLs, then hands all paths over at once.
func loadPaths(_ providers: [NSItemProvider], then handle: @escaping ([String]) -> Void) {
    let collector = PathCollector()
    let group = DispatchGroup()
    for provider in providers {
        group.enter()
        _ = provider.loadObject(ofClass: URL.self) { url, _ in
            if let path = url?.path { collector.add(path) }
            group.leave()
        }
    }
    group.notify(queue: .main) { handle(collector.paths) }
}

final class PathCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String] = []

    func add(_ path: String) {
        lock.lock(); storage.append(path); lock.unlock()
    }

    var paths: [String] {
        lock.lock(); defer { lock.unlock() }
        return storage
    }
}
