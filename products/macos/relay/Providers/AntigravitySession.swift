import AppKit
import Concurrency
import Darwin
import Encoding
import Files
import Foundation
import Processes
import RPC
import Subprocess
import Synchronization
import System
import Telemetry

// --- [MODELS] --------------------------------------------------------------------------

private nonisolated struct AntigravityStatusSettings: Encodable {
    struct StatusLine: Encodable {
        let enabled = true
        let command = #"""
            frame="$RELAY_ANTIGRAVITY_STATUS_DIR/status"
            /bin/cat > "$frame.$$" && /bin/mv -f "$frame.$$" "$frame"
            """#
    }

    struct Title: Encodable {
        let enabled = false
    }

    let statusLine = StatusLine()
    let title = Title()
}

// --- [SERVICES] ------------------------------------------------------------------------

nonisolated struct AntigravitySession: Sendable {
    // --- [STATE]

    private static let readLimit: Duration = .seconds(15)
    private static let planGrace: Duration = .seconds(1)
    private static let signInLimit: Duration = .seconds(300)

    private let environment: [Subprocess.Environment.Key: String]

    init(environment: [Subprocess.Environment.Key: String]) {
        self.environment = environment
    }

    // --- [READING]

    func reading() async throws(AccountFailure) -> AntigravityReading {
        try await inTemporaryDirectory { (directory: URL) async throws(AccountFailure) in
            do throws(AccountFailure) {
                return try await reading(in: directory)
            } catch {
                guard !Task.isCancelled else { throw AccountFailure(.antigravity, .cancelled) }
                switch error.reason {
                    case .timedOut, .usageUnavailable:
                        let requiresSignIn = await requiresSignIn(in: directory)
                        guard !Task.isCancelled else { throw AccountFailure(.antigravity, .cancelled) }
                        guard !requiresSignIn else { throw AccountFailure(.antigravity, .signInRequired(.missing)) }
                    default: break
                }
                throw error
            }
        }
    }

    private func reading(in directory: URL) async throws(AccountFailure) -> AntigravityReading {
        let settings = directory.appending(path: "settings.json")
        let frame = directory.appending(path: "status")
        let watched: FileHandle
        let terminal: (master: FileDescriptor, slave: FileDescriptor)
        do {
            try JSONEncoder().encode(AntigravityStatusSettings()).write(to: settings, options: .atomic)
            let descriptor = try FileDescriptor.open(FilePath(directory.path(percentEncoded: false)), .readOnly, options: [.eventOnly, .closeOnExec])
            watched = FileHandle(fileDescriptor: descriptor.rawValue, closeOnDealloc: true)
            terminal = try Self.openTerminal()
        } catch {
            throw AccountFailure(.antigravity, .filesystem(error))
        }
        defer {
            try? terminal.slave.close()
            try? terminal.master.close()
        }
        let invocation = invocation(
            ["--settings", settings.path(percentEncoded: false)],
            in: directory,
            updating: [
                "TERM": "xterm-256color", "RELAY_ANTIGRAVITY_STATUS_DIR": directory.path(percentEncoded: false),
            ],
        )
        return try await Task.withTimeout(Self.readLimit, expired: AccountFailure(.antigravity, .timedOut(Self.readLimit))) { () async throws(AccountFailure) in
            try await Task.race { () async throws(AccountFailure) in
                let first = try await Self.waitForReading(frame, watching: watched, includesPlan: false)
                guard first.identity.plan == nil else { return first }
                return try await Task.withTimeout(Self.planGrace) { () async throws(AccountFailure) in
                    try await Self.waitForReading(frame, watching: watched, includesPlan: true)
                } ?? first
            } against: { () async throws(AccountFailure) in
                let status: TerminationStatus
                do {
                    status = try await Subprocess.run(invocation, input: .fileDescriptor(terminal.slave, closeAfterSpawningProcess: false), output: .discarded, error: .discarded).terminationStatus
                    try Task.checkCancellation()
                } catch {
                    throw Self.processFailure(error)
                }
                guard status.isSuccess else {
                    throw AccountFailure(.antigravity, child: ProcessFailure(subject: Provider.antigravity.tool, reason: .exit(status, standardError: "")))
                }
                guard let reading = try Self.reading(from: frame) else { throw AccountFailure(.antigravity, .usageUnavailable) }
                return reading
            }
        }
    }

    private static func waitForReading(_ frame: URL, watching directory: FileHandle, includesPlan: Bool) async throws(AccountFailure) -> AntigravityReading {
        for await _ in FileEvent.events(of: directory, eventMask: .write) {
            if Task.isCancelled { break }
            if let reading = try reading(from: frame), !includesPlan || reading.identity.plan != nil { return reading }
        }
        throw AccountFailure(.antigravity, .cancelled)
    }

    private static func reading(from frame: URL) throws(AccountFailure) -> AntigravityReading? {
        let data: Data?
        do throws(FileFailure) { data = try FileFailure.ifPresent(frame) { try Data(contentsOf: frame) } } catch {
            throw AccountFailure(.antigravity, .filesystem(error))
        }
        guard let data else { return nil }
        return try AntigravityReading.decode(data, observedAt: Date())
    }

    private static func openTerminal() throws(Errno) -> (master: FileDescriptor, slave: FileDescriptor) {
        var master: CInt = -1
        var slave: CInt = -1
        guard unsafe openpty(&master, &slave, nil, nil, nil) == 0 else { throw Errno(rawValue: errno) }
        guard fcntl(master, F_SETFD, FD_CLOEXEC) == 0, fcntl(slave, F_SETFD, FD_CLOEXEC) == 0 else {
            let failure = Errno(rawValue: errno)
            _ = close(master)
            _ = close(slave)
            throw failure
        }
        return (FileDescriptor(rawValue: master), FileDescriptor(rawValue: slave))
    }

    // --- [AUTHENTICATION_STATUS]

    private enum ACPMethod: String, Sendable {
        case initialize
        case listSessions = "session/list"
    }

    private enum ACPErrorCode: Int {
        case authenticationRequired = -32000
        case methodNotFound = -32601
    }

    private struct ACPInitializeParams: Encodable, Sendable {
        struct ClientInfo: Encodable, Sendable {
            let name = ProgramIdentity.current.identifier
            let version: String
        }

        let protocolVersion = 1
        let clientCapabilities: [String: JSONValue] = [:]
        let clientInfo = ProgramIdentity.current.version.map { ClientInfo(version: $0) }
    }

    private struct ACPInitialization: Decodable, Sendable {
        struct AgentCapabilities: Decodable {
            struct SessionCapabilities: Decodable {
                let list: [String: JSONValue]?
            }

            let sessionCapabilities: SessionCapabilities?
        }

        let protocolVersion: Int
        let agentCapabilities: AgentCapabilities
    }

    private typealias ACPConnection = RPCConnection<ACPMethod, RPCFailure>

    private static let authenticationCheckLimit: Duration = .seconds(4)

    private func requiresSignIn(in directory: URL) async -> Bool {
        let invocation = invocation(["acp"], in: directory)
        let path = directory.path(percentEncoded: false)
        let required = try? await Task.withTimeout(Self.authenticationCheckLimit) {
            try Task.checkCancellation()
            let result = try await Subprocess.run(invocation, input: .inputWriter, output: .sequence, error: .discarded) { execution in
                let input = execution.standardInputWriter
                return await ACPConnection.run(
                    reading: execution.standardOutput.strings(separatedBy: .unicodeScalarSequence(["\n"])).map { line in Data(line.utf8) },
                    writing: { line in _ = try await input.write(line) },
                    timeout: Self.authenticationCheckLimit,
                    handler: { _, _ throws(RPCError) in throw RPCError(code: ACPErrorCode.methodNotFound.rawValue, message: "Unsupported client method") },
                    failure: { $0 },
                ) { connection in
                    let missingSignIn = await Self.requiresSignIn(over: connection, matching: path)
                    try? await input.finish()
                    return missingSignIn
                }
            }
            return result.terminationStatus.isSuccess && result.closureResult
        }
        return required ?? false
    }

    private static func requiresSignIn(over connection: ACPConnection, matching path: String) async -> Bool {
        let params = ACPInitializeParams()
        guard let initialization = try? await connection.request(.initialize, params: params, returning: ACPInitialization.self),
            initialization.protocolVersion == params.protocolVersion, initialization.agentCapabilities.sessionCapabilities?.list != nil, !Task.isCancelled
        else { return false }
        do throws(RPCFailure) {
            try await connection.request(.listSessions, params: ["cwd": path])
            return false
        } catch {
            guard error.subject == ACPMethod.listSessions.rawValue,
                case .refused(let refusal) = error.reason
            else { return false }
            return refusal.code == ACPErrorCode.authenticationRequired.rawValue
        }
    }

    // --- [SIGN_IN]

    func signIn(codes: AsyncStream<String>) async throws(AccountFailure) -> AntigravityReading {
        try await inTemporaryDirectory { (directory: URL) async throws(AccountFailure) in
            let invocation = invocation(["acp", "--login"], in: directory)
            try await Task.withTimeout(Self.signInLimit, expired: AccountFailure(.antigravity, .timedOut(Self.signInLimit))) { () async throws(AccountFailure) in
                do {
                    let result = try await Subprocess.run(invocation, input: .inputWriter, output: .sequence, error: .discarded) { execution in
                        try await Self.authorize(from: execution.standardOutput, writing: execution.standardInputWriter, codes: codes)
                    }
                    try Task.checkCancellation()
                    guard result.terminationStatus.isSuccess else { throw AccountFailure(.antigravity, .signInRefused(reason: nil)) }
                } catch {
                    throw Self.processFailure(error)
                }
            }
        }
        return try await reading()
    }

    private static func authorize(from output: SubprocessOutputSequence, writing input: StandardInputWriter, codes: AsyncStream<String>) async throws {
        let (pages, page) = AsyncStream<URL>.makeStream(bufferingPolicy: .bufferingOldest(1))
        let submitting = Mutex(false)
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                defer { page.finish() }
                var offeredPage = false
                for try await line in output.strings() {
                    if !offeredPage, let url = Self.googleSignInPage(from: line) {
                        offeredPage = true
                        page.yield(url)
                        page.finish()
                    }
                }
                guard submitting.withLock({ $0 }) else {
                    throw AccountFailure(.antigravity, Task.isCancelled ? .cancelled : .signInRefused(reason: nil))
                }
            }
            group.addTask {
                guard let url = await pages.first(where: { _ in true }) else { throw AccountFailure(.antigravity, Task.isCancelled ? .cancelled : .signInRefused(reason: nil)) }
                try Task.checkCancellation()
                guard await MainActor.run(body: { NSWorkspace.shared.open(url) }) else { throw AccountFailure(.antigravity, .signInPageUnopened) }
                let code = await codes.first { value in
                    let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
                    return !trimmed.isEmpty && trimmed.utf8.count <= 8192 && trimmed.rangeOfCharacter(from: .controlCharacters) == nil
                }
                guard let code else { throw AccountFailure(.antigravity, .cancelled) }
                try Task.checkCancellation()
                submitting.withLock { $0 = true }
                _ = try await input.write(code.trimmingCharacters(in: .whitespacesAndNewlines) + "\n")
                try await input.finish()
            }
            for try await _ in group {}
        }
    }

    private static func googleSignInPage(from line: String) -> URL? {
        guard let url = URL(string: line.trimmingCharacters(in: .whitespaces)),
            url.scheme == "https", url.host(percentEncoded: false) == "accounts.google.com",
            url.user(percentEncoded: false) == nil, url.password(percentEncoded: false) == nil,
            url.port == nil || url.port == 443
        else { return nil }
        return url
    }

    // --- [PROCESSES]

    private func inTemporaryDirectory<Value>(_ work: (URL) async throws(AccountFailure) -> Value) async throws(AccountFailure) -> Value {
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        do {
            try Task.checkCancellation()
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        } catch is CancellationError {
            throw AccountFailure(.antigravity, .cancelled)
        } catch {
            throw AccountFailure(.antigravity, .filesystem(error))
        }
        defer { try? FileManager.default.removeItem(at: directory) }
        return try await work(directory)
    }

    private func invocation(_ arguments: [String], in directory: URL, updating overrides: [Subprocess.Environment.Key: String?] = [:]) -> Configuration {
        Configuration(
            executable: .name("agy"),
            arguments: Arguments(arguments + ["--log-file", "/dev/null"]),
            environment: .custom(environment).updating(overrides),
            workingDirectory: FilePath(directory.path(percentEncoded: false)),
            platformOptions: .session(shutDownWithin: .seconds(1)),
        )
    }

    private static func processFailure(_ error: any Error) -> AccountFailure {
        if Task.isCancelled || error is CancellationError { return AccountFailure(.antigravity, .cancelled) }
        if let failure = error as? AccountFailure { return failure }
        return AccountFailure(.antigravity, child: ProcessFailure(subject: Provider.antigravity.tool, error))
    }
}
