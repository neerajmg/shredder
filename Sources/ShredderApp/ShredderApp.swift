import AppKit
import ShredKit
import SwiftUI

@main
struct ShredderApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene {
        WindowGroup("Shredder") {
            ContentView()
                .frame(minWidth: 620, minHeight: 500)
        }
        .defaultSize(width: 720, height: 580)
        .windowResizability(.contentMinSize)
        .commands {
            CommandGroup(replacing: .newItem) {}
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        // Also behave like a normal app when started outside a bundle (development).
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        #if DEBUG
        if let folder = ProcessInfo.processInfo.environment["SHREDDER_SNAPSHOT_DIR"] {
            Snapshots.capture(into: folder)
        }
        #endif
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}

/// Services shared by every screen.
enum Services {
    static let user = UserContext.current()
    static let hardware = HardwareInfo.current()

    static func inspector() -> VolumeInspector { VolumeInspector() }

    static func shredder(_ options: ShredOptions, inspector: VolumeInspector) -> FileShredder {
        FileShredder(options: options, inspector: inspector, hardware: hardware, safety: user.safetyGuard(),
                     copyChecker: CopyFinder(inspector: inspector, homeDirectory: user.homeDirectory),
                     containers: ContainerStore(user: user, hardware: hardware, inspector: inspector))
    }

    /// The bundled command-line tool, which runs admin steps as root.
    static var cliPath: String? {
        let bundled = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/shredder").path
        if FileManager.default.isExecutableFile(atPath: bundled) { return bundled }
        // Development: next to the app binary in .build.
        let sibling = (CommandLine.arguments[0] as NSString).deletingLastPathComponent + "/shredder"
        return FileManager.default.isExecutableFile(atPath: sibling) ? sibling : nil
    }
}

/// A thread-safe stop flag shared with background work.
final class StopFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false

    var isSet: Bool {
        lock.lock(); defer { lock.unlock() }
        return value
    }

    func set() {
        lock.lock(); value = true; lock.unlock()
    }
}

/// Limits how often progress updates reach the main thread.
final class Throttle: @unchecked Sendable {
    private let lock = NSLock()
    private var last = Date.distantPast
    let interval: TimeInterval

    init(_ interval: TimeInterval = 0.1) { self.interval = interval }

    func allow() -> Bool {
        lock.lock(); defer { lock.unlock() }
        let now = Date()
        guard now.timeIntervalSince(last) >= interval else { return false }
        last = now
        return true
    }
}

extension Notification.Name {
    #if DEBUG
    static let snapshotAddPaths = Notification.Name("ShredderSnapshotAddPaths")
    static let snapshotShred = Notification.Name("ShredderSnapshotShred")
    static let snapshotWipe = Notification.Name("ShredderSnapshotWipe")
    #endif
}

#if DEBUG
/// Development aid: renders screens of the app's own window to PNG files
/// (no screen-recording permission needed). Not compiled into release builds.
///   SHREDDER_SNAPSHOT_DIR=<folder>     where to write the images
///   SHREDDER_SNAPSHOT_ADD=<a:b:...>    files to put on the Delete list
///   SHREDDER_SNAPSHOT_SHRED=1          really delete them, to capture the result screen
///   SHREDDER_SNAPSHOT_DRIVE=diskN      open the erase screen for that drive (with SHREDDER_SHOW_DISK_IMAGES for images)
@MainActor
enum Snapshots {
    static func capture(into folder: String) {
        try? FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        // The window's translucent background isn't captured; light mode keeps text readable.
        NSApp.appearance = NSAppearance(named: .aqua)
        let environment = ProcessInfo.processInfo.environment
        let demo = environment["SHREDDER_SNAPSHOT_ADD"]?.split(separator: ":").map(String.init) ?? []
        Task { @MainActor in
            @MainActor func shot(_ name: String, after seconds: Double) async {
                try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                write(name, into: folder)
            }
            await shot("home", after: 2)
            if !demo.isEmpty {
                NotificationCenter.default.post(name: .snapshotAddPaths, object: demo)
                await shot("delete-list", after: 3)
                if environment["SHREDDER_SNAPSHOT_SHRED"] == "1" {
                    NotificationCenter.default.post(name: .snapshotShred, object: nil)
                    await shot("delete-result", after: 6)
                }
            }
            NotificationCenter.default.post(name: .snapshotWipe, object: nil)
            await shot("wipe", after: 4)
            if let drive = environment["SHREDDER_SNAPSHOT_DRIVE"] {
                NotificationCenter.default.post(name: .snapshotWipe, object: drive)
                await shot("wipe-confirm", after: 4)
            }
            NSApp.terminate(nil)
        }
    }

    static func write(_ name: String, into folder: String) {
        guard let view = NSApp.windows.first(where: { $0.isVisible })?.contentView,
              let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?
            .write(to: URL(fileURLWithPath: folder + "/" + name + ".png"))
    }
}
#endif
