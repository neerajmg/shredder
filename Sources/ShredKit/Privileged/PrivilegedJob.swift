import Darwin
import Foundation

/// Work that needs admin rights, handed from the app to the bundled CLI
/// (`shredder run-job <file>`), which macOS runs as root after the user
/// enters an admin password. The job names only identifiers the CLI checks
/// again as root; no file names or user text reach a shell.
public struct PrivilegedJob: Codable, Sendable, Equatable {
    public enum Action: Codable, Sendable, Equatable {
        case wipeDrive(identity: DiskIdentity, settings: DriveWipeSettings)
        case purgeSnapshots(path: String, names: [String])
        case traces(modules: [String], names: [String], everything: Bool)
    }

    public var id: String
    public var userName: String
    public var homeDirectory: String
    public var action: Action

    public init(user: UserContext, action: Action) {
        id = UUID().uuidString
        userName = user.userName
        homeDirectory = user.homeDirectory
        self.action = action
    }
}

/// Drive wipe settings that can travel in a job file. Reformatting with a
/// password is done afterwards by the app itself, so passwords never touch disk.
public struct DriveWipeSettings: Codable, Sendable, Equatable {
    public var passes: Int?
    public var verify: DriveVerifyMode
    public var encryptedSinceFirstUse: Bool
    public var declaredRotational: Bool
    public var allowDiskImages: Bool

    public init(passes: Int?, verify: DriveVerifyMode, encryptedSinceFirstUse: Bool, declaredRotational: Bool,
                allowDiskImages: Bool) {
        self.passes = passes
        self.verify = verify
        self.encryptedSinceFirstUse = encryptedSinceFirstUse
        self.declaredRotational = declaredRotational
        self.allowDiskImages = allowDiskImages
    }

    public var options: DriveWipeOptions {
        var options = DriveWipeOptions()
        options.passes = passes
        options.verify = verify
        options.encryptedSinceFirstUse = encryptedSinceFirstUse
        options.declaredRotational = declaredRotational
        options.allowDiskImages = allowDiskImages
        options.reformat = .none
        return options
    }
}

public struct JobProgress: Codable, Sendable, Equatable {
    public var message: String
    public var fraction: Double

    public init(message: String, fraction: Double) {
        self.message = message
        self.fraction = fraction
    }
}

public struct JobResult: Codable, Sendable, Equatable {
    public var ok: Bool
    public var message: String
    public var assurance: Assurance?
    public var details: [String]
    public var cancelled: Bool

    public init(ok: Bool, message: String, assurance: Assurance? = nil, details: [String] = [], cancelled: Bool = false) {
        self.ok = ok
        self.message = message
        self.assurance = assurance
        self.details = details
        self.cancelled = cancelled
    }
}

/// File layout of a job folder, shared by the app and the CLI.
public struct JobFolder: Sendable {
    public let path: String
    public var jobFile: String { path + "/job.json" }
    public var progressFile: String { path + "/progress.json" }
    public var resultFile: String { path + "/result.json" }
    /// Created by the app to ask the job to stop.
    public var cancelFile: String { path + "/cancel" }

    public init(path: String) { self.path = path }

    /// A new private folder (owner-only) in the user's temporary folder,
    /// which Time Machine never backs up.
    public static func create() throws -> JobFolder {
        var template = Array((NSTemporaryDirectory() + "shredder-job.XXXXXX").utf8CString)
        guard let made = mkdtemp(&template) else {
            throw ShredError.posix(operation: "create job folder", path: NSTemporaryDirectory(), code: errno)
        }
        return JobFolder(path: String(cString: made))
    }

    public func remove() {
        try? FileManager.default.removeItem(atPath: path)
    }

    static func write<T: Encodable>(_ value: T, to path: String, owner: UserContext?) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(value)
        let temporary = path + ".tmp"
        let fd = open(temporary, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw ShredError.posix(operation: "write", path: temporary, code: errno) }
        _ = data.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, data.count) }
        close(fd)
        if let owner, getuid() == 0, let pw = getpwnam(owner.userName) {
            _ = lchown(temporary, pw.pointee.pw_uid, pw.pointee.pw_gid)
        }
        guard rename(temporary, path) == 0 else { throw ShredError.posix(operation: "rename", path: path, code: errno) }
    }

    static func read<T: Decodable>(_ type: T.Type, from path: String) -> T? {
        guard let data = FileManager.default.contents(atPath: path) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(type, from: data)
    }

    public func writeJob(_ job: PrivilegedJob) throws { try Self.write(job, to: jobFile, owner: nil) }
    public func writeProgress(_ progress: JobProgress, owner: UserContext) { try? Self.write(progress, to: progressFile, owner: owner) }
    public func writeResult(_ result: JobResult, owner: UserContext) throws { try Self.write(result, to: resultFile, owner: owner) }
    public func readProgress() -> JobProgress? { Self.read(JobProgress.self, from: progressFile) }
    public func readResult() -> JobResult? { Self.read(JobResult.self, from: resultFile) }
    public var isCancelled: Bool { POSIX.exists(cancelFile) }

    /// Loads a job as root, refusing one that another user could have
    /// written or that claims a home folder other than its user's.
    public func loadVerifiedJob() throws -> (PrivilegedJob, UserContext) {
        guard let job = Self.read(PrivilegedJob.self, from: jobFile) else {
            throw ShredError.invalidArgument("Can't read the job file")
        }
        guard let pw = getpwnam(job.userName) else { throw ShredError.invalidArgument("Unknown user in job") }
        let home = String(cString: pw.pointee.pw_dir)
        guard POSIX.normalize(home) == POSIX.normalize(job.homeDirectory) else {
            throw ShredError.invalidArgument("The job's home folder doesn't belong to its user")
        }
        for item in [path, jobFile] {
            let st = try POSIX.lstat(item)
            guard UInt32(st.mode & 0o022) == 0, !st.isSymlink else {
                throw ShredError.invalidArgument("Job files must be private to their user")
            }
            var s = stat()
            guard Darwin.lstat(item, &s) == 0, s.st_uid == pw.pointee.pw_uid else {
                throw ShredError.invalidArgument("The job file doesn't belong to its user")
            }
        }
        return (job, UserContext(userName: job.userName, homeDirectory: home))
    }
}
