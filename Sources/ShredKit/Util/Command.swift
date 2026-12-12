import Foundation

public struct CommandResult: Sendable {
    public let status: Int32
    public let stdout: Data
    public let stderr: Data

    public var output: String { String(decoding: stdout, as: UTF8.self) }
    public var errorOutput: String { String(decoding: stderr, as: UTF8.self) }
    public var succeeded: Bool { status == 0 }
}

/// Runs external tools. Arguments are always passed as an array straight to
/// the executable: never through a shell, so file names can't inject commands.
public enum Command {
    /// - Parameters:
    ///   - stdin: bytes written to the tool's standard input, then closed.
    ///     Used for secrets (container keys) so they never appear in the
    ///     process argument list.
    public static func run(_ executable: String, _ arguments: [String], stdin: Data? = nil) throws -> CommandResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        // Keep the user's locale out of tool output we parse.
        var environment = ProcessInfo.processInfo.environment
        environment["LC_ALL"] = "C"
        process.environment = environment

        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe
        let inPipe: Pipe?
        if stdin != nil {
            let pipe = Pipe()
            process.standardInput = pipe
            inPipe = pipe
        } else {
            process.standardInput = FileHandle.nullDevice
            inPipe = nil
        }

        do {
            try process.run()
        } catch {
            throw ShredError.command(name: (executable as NSString).lastPathComponent, status: -1,
                                     message: error.localizedDescription)
        }

        // Drain both pipes concurrently so a chatty tool can't block on a full pipe.
        let collected = PipeCollector()
        let group = DispatchGroup()
        for (index, pipe) in [outPipe, errPipe].enumerated() {
            group.enter()
            let handle = pipe.fileHandleForReading
            DispatchQueue.global(qos: .userInitiated).async {
                let data = handle.readDataToEndOfFile()
                collected.set(index, data)
                group.leave()
            }
        }
        if let inPipe, let stdin {
            let handle = inPipe.fileHandleForWriting
            try? handle.write(contentsOf: stdin)
            try? handle.close()
        }
        group.wait()
        process.waitUntilExit()
        return CommandResult(status: process.terminationStatus, stdout: collected.get(0), stderr: collected.get(1))
    }

    /// Runs a tool and throws if it exits with a non-zero status.
    @discardableResult
    public static func check(_ executable: String, _ arguments: [String], stdin: Data? = nil) throws -> CommandResult {
        let result = try run(executable, arguments, stdin: stdin)
        guard result.succeeded else {
            let message = result.errorOutput.isEmpty ? result.output : result.errorOutput
            throw ShredError.command(name: (executable as NSString).lastPathComponent, status: result.status,
                                     message: message.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return result
    }

    /// Runs a tool that prints a property list and decodes it.
    public static func plist(_ executable: String, _ arguments: [String]) throws -> [String: Any] {
        let result = try check(executable, arguments)
        guard let object = try? PropertyListSerialization.propertyList(from: result.stdout, format: nil),
              let dictionary = object as? [String: Any] else {
            throw ShredError.command(name: (executable as NSString).lastPathComponent, status: 0,
                                     message: "unexpected output (not a property list)")
        }
        return dictionary
    }
}

private final class PipeCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var data: [Int: Data] = [:]

    func set(_ index: Int, _ value: Data) {
        lock.lock(); defer { lock.unlock() }
        data[index] = value
    }

    func get(_ index: Int) -> Data {
        lock.lock(); defer { lock.unlock() }
        return data[index] ?? Data()
    }
}
