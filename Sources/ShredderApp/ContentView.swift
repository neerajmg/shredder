import ShredKit
import SwiftUI

enum Route: Hashable {
    case delete
    /// Optionally with a drive (BSD name) already chosen.
    case wipe(String?)
}

@MainActor
final class Router: ObservableObject {
    @Published var path: [Route] = []

    func home() { path = [] }
}

enum MoreTool: String, Identifiable {
    case containers, traces, health
    var id: String { rawValue }
}

struct ContentView: View {
    @StateObject private var router = Router()
    @StateObject private var deleteModel = DeleteModel()
    @StateObject private var wipeModel = WipeModel()
    @State private var tool: MoreTool?

    var body: some View {
        NavigationStack(path: $router.path) {
            HomeView(
                onDeleteFiles: {
                    let chosen = Panels.chooseItems(prompt: "Choose")
                    guard !chosen.isEmpty else { return }
                    deleteModel.start(with: chosen)
                    router.path = [.delete]
                },
                onDrop: { paths in
                    deleteModel.start(with: paths)
                    router.path = [.delete]
                },
                onWipe: { router.path = [.wipe(nil)] })
            .navigationTitle("Shredder")
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Menu {
                        Button("Encrypted Containers…") { tool = .containers }
                        Button("Clean Traces…") { tool = .traces }
                        Button("Health Check…") { tool = .health }
                    } label: {
                        Label("More", systemImage: "ellipsis.circle")
                    }
                    .help("More tools")
                }
            }
            .navigationDestination(for: Route.self) { route in
                switch route {
                case .delete:
                    DeleteFlowView(model: deleteModel, router: router).navigationTitle("Delete Files")
                case .wipe(let preselected):
                    WipeFlowView(model: wipeModel, router: router, preselected: preselected).navigationTitle("Wipe a Drive")
                }
            }
        }
        .sheet(item: $tool) { tool in
            MoreToolSheet(tool: tool)
        }
        #if DEBUG
        .onReceive(NotificationCenter.default.publisher(for: .snapshotAddPaths)) { note in
            if let paths = note.object as? [String] {
                deleteModel.start(with: paths)
                router.path = [.delete]
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .snapshotShred)) { _ in deleteModel.shred() }
        .onReceive(NotificationCenter.default.publisher(for: .snapshotWipe)) { note in
            router.path = [.wipe(note.object as? String)]
        }
        #endif
    }
}

struct MoreToolSheet: View {
    let tool: MoreTool
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
            .padding(12)
            Divider()
            switch tool {
            case .containers: ContainersView()
            case .traces: TracesView()
            case .health: HealthView()
            }
        }
        .frame(minWidth: 680, minHeight: 600)
    }
}
