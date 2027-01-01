internal import Darwin
internal import Encoding
internal import Foundation
public import Subprocess
internal import System

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Environment {
    public static func loginShell(
        within timeout: Duration, shutDownWithin grace: Duration = .zero, outputLimit: Int = Configuration.outputByteLimit, errorLimit: Int = Configuration.outputByteLimit,
        updating updates: [Key: String?] = [:], clock: some Clock<Duration> = SuspendingClock()
    ) async throws(ProcessError) -> [Key: String] {
        try await ProcessError.withDeadline(in: timeout, clock: clock) { () async throws(ProcessError) in
            try ProcessError.require(
                updates.allSatisfy { key, value in
                    let name = key.rawValue.utf8
                    return !name.isEmpty && !name.contains { $0 == 0 || $0 == UInt8(ascii: "=") } && value?.utf8.contains(0) != true
                }, .system(.invalidArgument))
            let (user, home, login) = try account(of: getuid(), capacity: max(sysconf(_SC_GETPW_R_SIZE_MAX), Int(MAXPATHLEN)))
            let shell = FilePath(login.isEmpty ? _PATH_BSHELL : login)
            let marker = UUID().uuidString
            let command = Configuration(
                executable: .path(shell),
                arguments: Arguments(
                    executablePathOverride: shell.lastComponent.map { name in "-" + name.string }, remainingValues: ["-c", #"/usr/bin/printf '%s\000' "# + marker + "; exec /usr/bin/env -0"]),
                environment: .custom(["HOME": home, "LOGNAME": user, "PATH": _PATH_DEFPATH, "SHELL": shell.string, "USER": user]).updating(updates), workingDirectory: FilePath(home),
                platformOptions: .session(shutDownWithin: grace))
            let printed = try await command.output(.data(limit: outputLimit), errorLimit: errorLimit)
            let start = try ProcessError.require(printed.range(of: Data((marker + "\0").utf8))?.upperBound, or: .environmentMissing(shell: shell))
            return variables(printed[start...].split(separator: 0))
        }
    }

    static func variables<Bytes: Collection<UInt8>>(_ records: some Sequence<Bytes>) -> [Key: String] {
        Dictionary(
            records.lazy.compactMap { record -> (Key, String)? in
                record.firstIndex(of: UInt8(ascii: "=")).flatMap { equals in
                    Key(rawValue: String(decoding: record[..<equals], as: UTF8.self)).map { key in (key, String(decoding: record[record.index(after: equals)...], as: UTF8.self)) }
                }
            }, uniquingKeysWith: { first, _ in first })
    }

    private static func account(of uid: uid_t, capacity: Int) throws(ProcessError) -> (user: String, home: String, shell: String) {
        do throws(ProcessError) {
            return try withUnsafeTemporaryAllocation(of: CChar.self, capacity: capacity) {
                (buffer: UnsafeMutableBufferPointer<CChar>) throws(ProcessError) -> (user: String, home: String, shell: String) in
                var record = unsafe passwd()
                var found: UnsafeMutablePointer<passwd>?
                let status = unsafe getpwuid_r(uid, &record, buffer.baseAddress, buffer.count, &found)
                return switch (status, unsafe found) {
                case (0, .some): unsafe (String(cString: record.pw_name), String(cString: record.pw_dir), String(cString: record.pw_shell))
                case (0, nil): throw .userMissing(uid)
                case (let status, _): throw .system(Errno(rawValue: status))
                }
            }
        } catch .system(.outOfRange) where capacity <= Int.max / 2 { return try account(of: uid, capacity: capacity * 2) }
    }
}
