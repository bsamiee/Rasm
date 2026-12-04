import Concurrency
import Foundation
package import Subprocess
package import System

// --- [MODELS] --------------------------------------------------------------------------

extension PlatformOptions {
    package static func session(shutDownWithin grace: Duration) -> Self {
        var options = Self()
        options.createSession = true
        options.teardownSequence = [.gracefulShutDown(toProcessGroup: true, allowedDurationToNextStep: grace)]
        return options
    }

    package func spawning(startSuspended: Bool = false, inheriting descriptors: [FileDescriptor] = []) -> Self {
        var options = self
        let configured = unsafe preSpawnProcessConfigurator
        unsafe options.preSpawnProcessConfigurator = { (attributes: inout posix_spawnattr_t?, actions: inout posix_spawn_file_actions_t?) throws -> Void in
            try unsafe configured?(&attributes, &actions)
            if startSuspended {
                var flags: Int16 = 0
                let read = unsafe posix_spawnattr_getflags(&attributes, &flags)
                guard read == 0 else { throw Errno(rawValue: read) }
                let suspended = unsafe posix_spawnattr_setflags(&attributes, flags | Int16(POSIX_SPAWN_START_SUSPENDED))
                guard suspended == 0 else { throw Errno(rawValue: suspended) }
            }
            for descriptor in descriptors {
                let flags = fcntl(descriptor.rawValue, F_GETFD)
                guard flags >= 0, fcntl(descriptor.rawValue, F_SETFD, flags & ~FD_CLOEXEC) == 0 else { throw Errno(rawValue: errno) }
                let inherited = unsafe posix_spawn_file_actions_addinherit_np(&actions, descriptor.rawValue)
                guard inherited == 0 else { throw Errno(rawValue: inherited) }
            }
        }
        return options
    }
}

extension Configuration {
    @discardableResult
    package func run<Input: InputProtocol, Output: OutputProtocol, ErrorOutput: ErrorOutputProtocol, Value: Sendable>(
        input: Input,
        output: Output,
        error: ErrorOutput,
        within timeout: Duration? = nil,
        body: @escaping @Sendable (Execution<Input, Output, ErrorOutput>) async throws -> Value,
    ) async throws(ProcessFailure) -> ExecutionResult<Value, Output, ErrorOutput> where ErrorOutput.OutputType == String {
        let subject = "\(executable) \(arguments)"
        let execute: @Sendable () async throws(ProcessFailure) -> ExecutionResult<Value, Output, ErrorOutput> = { () async throws(ProcessFailure) in
            let result: ExecutionResult<Value, Output, ErrorOutput>
            do {
                result = try await Subprocess.run(self, input: input, output: output, error: error, body: body)
                try Task.checkCancellation()
            } catch {
                throw ProcessFailure(subject: subject, error)
            }
            guard result.terminationStatus.isSuccess else { throw ProcessFailure(subject: subject, reason: .exit(result.terminationStatus, standardError: result.standardError)) }
            return result
        }
        guard let timeout else { return try await execute() }
        return try await Task.withTimeout(timeout, expired: ProcessFailure(subject: subject, reason: .timedOut(timeout)), execute)
    }
}

extension Environment {
    package static func loginShell(within timeout: Duration) async throws(ProcessFailure) -> [Key: String] {
        let uid = getuid()
        let entry: (user: String, home: String, shell: String)?
        do throws(Errno) { entry = try account(of: uid, capacity: max(sysconf(_SC_GETPW_R_SIZE_MAX), 1)) } catch {
            throw ProcessFailure(subject: "User database entry of uid \(uid)", reason: .system(error))
        }
        guard case (let user, let home, let login)? = entry else { throw ProcessFailure(subject: "User database entry of uid \(uid)", reason: .notFound) }
        let shell = FilePath(login.isEmpty ? _PATH_BSHELL : login)
        let marker = UUID().uuidString
        let printed: String = try await Configuration(
            executable: .path(shell),
            arguments: Arguments(
                executablePathOverride: shell.lastComponent.map { (name: FilePath.Component) -> String in "-" + name.string },
                remainingValues: ["-c", "printf %s \(marker); exec /usr/bin/env -0"],
            ),
            environment: .custom(["HOME": home, "LOGNAME": user, "PATH": _PATH_DEFPATH, "SHELL": shell.string, "USER": user]),
            workingDirectory: FilePath(home),
            platformOptions: .session(shutDownWithin: timeout),
        )
        .run(input: .none, output: .string(limit: sysconf(_SC_ARG_MAX)), error: .string(limit: 1 << 20), within: timeout) { _ in }
        .standardOutput
        guard let start = printed.firstRange(of: marker)?.upperBound else { throw ProcessFailure(subject: "Environment printed by \(shell.string)", reason: .notFound) }
        return Dictionary(
            printed[start...].split(separator: "\0").lazy.compactMap { variable in
                guard let equals = variable.firstIndex(of: "="), let key = Self.Key(rawValue: String(variable[..<equals])) else { return nil }
                return (key, String(variable[variable.index(after: equals)...]))
            }
        ) { first, _ in first }
    }

    private static func account(of uid: uid_t, capacity: Int) throws(Errno) -> (user: String, home: String, shell: String)? {
        do throws(Errno) {
            return try withUnsafeTemporaryAllocation(of: CChar.self, capacity: capacity) {
                (buffer: UnsafeMutableBufferPointer<CChar>) throws(Errno) -> (user: String, home: String, shell: String)? in
                var record = unsafe passwd()
                var found: UnsafeMutablePointer<passwd>?
                let status = unsafe getpwuid_r(uid, &record, buffer.baseAddress, buffer.count, &found)
                guard status == 0 else { throw Errno(rawValue: status) }
                return unsafe found == nil ? nil : (String(cString: record.pw_name), String(cString: record.pw_dir), String(cString: record.pw_shell))
            }
        } catch  where error == .outOfRange {
            return try account(of: uid, capacity: capacity * 2)
        }
    }
}
