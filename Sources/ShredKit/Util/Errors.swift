import Darwin

/// Errors raised by ShredKit. Messages that mention a path keep it in a
/// separate field so that callers can decide whether to show it: printing
/// file names to a terminal leaves a trace in scrollback.
public enum ShredError: Error, Sendable, Equatable {
    /// A safety rule refused the operation.
    case refused(path: String, reason: String)
    /// A system call failed.
    case posix(operation: String, path: String, code: Int32)
    /// The read-back check found data that differs from what was written.
    case verifyFailed(path: String)
    /// An external command (diskutil, tmutil, ...) failed.
    case command(name: String, status: Int32, message: String)
    /// The item changed between the preview and the operation.
    case changedSincePreview(path: String)
    case invalidArgument(String)
    case aborted(String)

    public var path: String? {
        switch self {
        case .refused(let path, _), .posix(_, let path, _), .verifyFailed(let path),
             .changedSincePreview(let path):
            return path
        case .command, .invalidArgument, .aborted:
            return nil
        }
    }

    /// Human-readable message. Pass `showPath: false` to keep file names out.
    public func message(showPath: Bool) -> String {
        let p: (String) -> String = { showPath ? " (\($0))" : "" }
        switch self {
        case .refused(let path, let reason):
            return "Refused\(p(path)): \(reason)"
        case .posix(let op, let path, let code):
            return "\(op) failed\(p(path)): \(String(cString: strerror(code)))"
        case .verifyFailed(let path):
            return "Read-back check failed\(p(path)): data on disk differs from what was written"
        case .command(let name, let status, let message):
            return "\(name) failed with status \(status): \(message)"
        case .changedSincePreview(let path):
            return "Item changed after the preview, skipped for safety\(p(path))"
        case .invalidArgument(let m):
            return m
        case .aborted(let m):
            return "Aborted: \(m)"
        }
    }
}

extension ShredError: CustomStringConvertible {
    public var description: String { message(showPath: true) }
}
