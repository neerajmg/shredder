import Foundation

/// App side of the admin bridge: writes a job, asks macOS to run the bundled
/// CLI as root (the standard password dialog), and follows its progress.
public enum PrivilegedRunner {
    /// Runs `job` with admin rights. Blocks until it finishes, so call it
    /// off the main thread. `isCancelled` is polled; when it turns true the
    /// job is asked to stop at its next checkpoint.
    public static func run(_ job: PrivilegedJob, cli: String,
                           onProgress: @escaping @Sendable (JobProgress) -> Void,
                           isCancelled: @escaping @Sendable () -> Bool) throws -> JobResult {
        let folder = try JobFolder.create()
        defer { folder.remove() }
        try folder.writeJob(job)

        // Paths reach the shell only through AppleScript's `quoted form of`,
        // and arrive as separate arguments (argv), never spliced into code.
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = [
            "-e", "on run argv",
            "-e", "with timeout of 172800 seconds",
            "-e", "do shell script (quoted form of item 1 of argv) & \" run-job \" & (quoted form of item 2 of argv) with prompt \"Shredder needs an administrator password for this step.\" with administrator privileges",
            "-e", "end timeout",
            "-e", "end run",
            cli, folder.path,
        ]
        let errorPipe = Pipe()
        process.standardError = errorPipe
        process.standardOutput = FileHandle.nullDevice
        try process.run()

        var askedToStop = false
        while process.isRunning {
            if !askedToStop && isCancelled() {
                FileManager.default.createFile(atPath: folder.cancelFile, contents: Data())
                askedToStop = true
            }
            if let progress = folder.readProgress() { onProgress(progress) }
            Thread.sleep(forTimeInterval: 0.3)
        }
        let errors = String(decoding: errorPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        if let result = folder.readResult() { return result }
        if errors.contains("-128") || errors.localizedCaseInsensitiveContains("canceled") {
            throw ShredError.aborted("Admin rights weren't granted, so nothing was changed")
        }
        throw ShredError.command(name: "admin step", status: process.terminationStatus,
                                 message: errors.trimmingCharacters(in: .whitespacesAndNewlines))
    }
}
