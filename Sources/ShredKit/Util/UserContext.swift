import Darwin
import Foundation

/// Who the tool is working for. When run with admin rights (sudo, or the
/// app's admin bridge) the process is root, but the files and safety rules
/// belong to the real user.
public struct UserContext: Sendable, Equatable {
    public let userName: String
    public let homeDirectory: String

    public init(userName: String, homeDirectory: String) {
        self.userName = userName
        self.homeDirectory = homeDirectory
    }

    public static func current() -> UserContext {
        let environment = ProcessInfo.processInfo.environment
        if getuid() == 0, let sudoUser = environment["SUDO_USER"], let pw = getpwnam(sudoUser) {
            return UserContext(userName: sudoUser, homeDirectory: String(cString: pw.pointee.pw_dir))
        }
        if let pw = getpwuid(getuid()) {
            return UserContext(userName: String(cString: pw.pointee.pw_name),
                               homeDirectory: String(cString: pw.pointee.pw_dir))
        }
        return UserContext(userName: NSUserName(), homeDirectory: NSHomeDirectory())
    }

    /// Where container keys live. Nothing here may ever be shredded by path.
    public var appSupportDirectory: String {
        homeDirectory + "/Library/Application Support/Shredder"
    }

    /// A safety guard for this user, protecting the key store and the
    /// running program itself.
    public func safetyGuard() -> SafetyGuard {
        var protected = [appSupportDirectory]
        let executable = POSIX.resolveParent(CommandLine.arguments.first.map {
            $0.hasPrefix("/") ? $0 : FileManager.default.currentDirectoryPath + "/" + $0
        } ?? "/")
        if let range = executable.range(of: ".app/") {
            protected.append(String(executable[..<range.lowerBound]) + ".app")
        } else {
            protected.append(executable)
        }
        return SafetyGuard(homeDirectory: homeDirectory, protectedTrees: protected)
    }
}
