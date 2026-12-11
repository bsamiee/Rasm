internal import Darwin
package import Errors
internal import Foundation
package import Subprocess
internal import System

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Environment {
    package static func loginShell(within timeout: Duration) async throws(DomainError<ProcessReason>) -> [Key: String] {
        let uid = getuid()
        let (user, home, login) = try account(of: uid, capacity: max(sysconf(_SC_GETPW_R_SIZE_MAX), 1))
        let shell = FilePath(login.isEmpty ? _PATH_BSHELL : login)
        let marker = UUID().uuidString
        let printed: String = try await Configuration(
            executable: .path(shell),
            arguments: Arguments(
                executablePathOverride: shell.lastComponent.map { name in "-" + name.string },
                remainingValues: ["-c", "printf %s \(marker); exec /usr/bin/env -0"],
            ),
            environment: .custom(["HOME": home, "LOGNAME": user, "PATH": _PATH_DEFPATH, "SHELL": shell.string, "USER": user]),
            workingDirectory: FilePath(home),
            platformOptions: .session(shutDownWithin: timeout),
        )
        .run(input: .none, output: .string(limit: sysconf(_SC_ARG_MAX)), error: .string(limit: 1 << 20), within: timeout) { _ in }
        .standardOutput
        guard let start = printed.firstRange(of: marker)?.upperBound else {
            throw DomainError<ProcessReason>(subject: "Environment printed by \(shell.string)", reason: .notFound)
        }
        return Dictionary(
            printed[start...].split(separator: "\0").lazy.compactMap { variable in
                guard let equals = variable.firstIndex(of: "="), let key = Self.Key(rawValue: String(variable[..<equals])) else { return nil }
                return (key, String(variable[variable.index(after: equals)...]))
            }
        ) { first, _ in first }
    }

    private static func account(of uid: uid_t, capacity: Int) throws(DomainError<ProcessReason>) -> (user: String, home: String, shell: String) {
        let subject = "User database entry of uid \(uid)"
        var capacity = capacity
        while capacity <= Int.max / 2 {
            do throws(DomainError<ProcessReason>) {
                return try withUnsafeTemporaryAllocation(of: CChar.self, capacity: capacity) {
                    (buffer: UnsafeMutableBufferPointer<CChar>) throws(DomainError<ProcessReason>) -> (user: String, home: String, shell: String) in
                    var record = unsafe passwd()
                    var found: UnsafeMutablePointer<passwd>?
                    let status = unsafe getpwuid_r(uid, &record, buffer.baseAddress, buffer.count, &found)
                    guard status == 0 else { throw DomainError<ProcessReason>(subject: subject, reason: .system(Errno(rawValue: status))) }
                    guard unsafe found != nil else { throw DomainError<ProcessReason>(subject: subject, reason: .notFound) }
                    return unsafe (String(cString: record.pw_name), String(cString: record.pw_dir), String(cString: record.pw_shell))
                }
            } catch  where error.reason == .system(.outOfRange) {
                capacity *= 2
            }
        }
        throw DomainError<ProcessReason>(subject: subject, reason: .system(.outOfRange))
    }
}
