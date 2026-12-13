internal import CasePathsCore
internal import Darwin
internal import Foundation
public import Subprocess
internal import System

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Environment {
    public struct LoginShellOptions: Equatable, Sendable {
        public var timeout: Duration
        public var shutdownGrace: Duration
        public var outputLimit: Int
        public var errorLimit: Int
        public var minimumPasswdBuffer: Int

        public init(
            timeout: Duration, shutdownGrace: Duration = .zero, outputLimit: Int = Configuration.outputByteLimit, errorLimit: Int = Configuration.outputByteLimit, minimumPasswdBuffer: Int = 1024
        ) {
            self.timeout = timeout
            self.shutdownGrace = shutdownGrace
            self.outputLimit = max(0, outputLimit)
            self.errorLimit = max(0, errorLimit)
            self.minimumPasswdBuffer = max(1, minimumPasswdBuffer)
        }
    }

    public static func loginShell<Value>(options: LoginShellOptions, as snapshot: ([Key: String]) -> Value = Self.custom) async throws(ProcessError) -> Value {
        let uid = getuid()
        try ProcessError.checkCancellation()
        let timeoutCheck: Result<Void, ProcessError> = options.timeout > .zero ? .success(()) : .failure(.init(.timedOut(options.timeout)))
        try timeoutCheck.get()
        let (user, home, login) = try account(of: uid, capacity: max(sysconf(_SC_GETPW_R_SIZE_MAX), options.minimumPasswdBuffer))
        let shell = FilePath(login.isEmpty ? _PATH_BSHELL : login)
        let marker = UUID().uuidString
        let command = Configuration(
            executable: .path(shell),
            arguments: Arguments(
                executablePathOverride: shell.lastComponent.map { name in "-" + name.string }, remainingValues: ["-c", #"/usr/bin/printf '%s\000' "# + marker + "; exec /usr/bin/env -0"]),
            environment: .custom(["HOME": home, "LOGNAME": user, "PATH": _PATH_DEFPATH, "SHELL": shell.string, "USER": user]), workingDirectory: FilePath(home),
            platformOptions: .session(shutDownWithin: options.shutdownGrace))
        let result = try await command.run(input: .none, output: .bytes(limit: options.outputLimit), error: .string(limit: options.errorLimit), within: options.timeout) { _ in }
        let printed = Data(result.standardOutput)
        let boundary = Data((marker + "\0").utf8)
        return switch printed.range(of: boundary) {
        case let range?: snapshot(variables(printed[range.upperBound...].split(separator: 0)))
        case nil: throw .init(.environmentMissing(shell: shell))
        }
    }

    public static func loginShell<Value>(
        within timeout: Duration, shutDownWithin grace: Duration = .zero, outputLimit: Int? = nil, as snapshot: ([Key: String]) -> Value = Self.custom
    ) async throws(ProcessError) -> Value {
        try await loginShell(options: LoginShellOptions(timeout: timeout, shutdownGrace: grace, outputLimit: outputLimit ?? Configuration.outputByteLimit), as: snapshot)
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
                case (0, nil): throw .init(.userMissing(uid))
                case (let status, _): throw .init(.system(Errno(rawValue: status)))
                }
            }
        } catch  where error.reason[case: \.system] == .outOfRange && capacity <= Int.max / 2 { return try account(of: uid, capacity: capacity * 2) }
    }
}
