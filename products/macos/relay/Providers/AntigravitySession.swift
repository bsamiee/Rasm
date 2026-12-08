import Applications
import CasePathsCore
import Concurrency
import Darwin
import Encoding
import Files
import Foundation
import Processes
import RPC
import Subprocess
import System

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

nonisolated struct AntigravityLogin: Sendable {
    private struct Fields: Decodable {
        struct Token: Decodable {
            let refreshToken: String?

            enum CodingKeys: String, CodingKey { case refreshToken = "refresh_token" }
        }

        let email: String?
        let token: Token?

        enum CodingKeys: String, CodingKey {
            case email = "id_token_email"
            case token
        }
    }

    static let filename = "antigravity-oauth-token"
    static let keyringPrefix = "go-keyring-base64:"
    let document: Data
    let identity: AccountIdentity

    var password: Data { Data((Self.keyringPrefix + document.base64EncodedString()).utf8) }

    init?(_ document: Data) throws(AccountFailure) {
        let fields = try JSONDecoder().decode(Fields.self, from: document, subject: Self.filename)
        guard fields.token?.refreshToken?.isEmpty == false else { return nil }
        identity = try AccountIdentity(accountID: fields.email?.lowercased(), organizationID: nil, email: fields.email, plan: nil)
        self.document = document
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

nonisolated struct AntigravitySession: Sendable {
    // --- [STATE]

    private static let readLimit: Duration = .seconds(15)
    private static let planGrace: Duration = .seconds(1)
    private static let signInLimit: Duration = .seconds(300)
    private static let activeLogin = KeychainItem(service: "gemini", account: "antigravity")

    private let locations: FileLocations
    private let environment: [Subprocess.Environment.Key: String]

    init(locations: FileLocations, environment: [Subprocess.Environment.Key: String]) {
        self.locations = locations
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

    // --- [ACP]

    private enum ACPMethod: String, Sendable {
        case initialize
        case authenticate
        case listSessions = "session/list"
    }

    private enum ACPErrorCode: Int {
        case authenticationRequired = -32000
        case methodNotFound = -32601
    }

    private struct ACPInitializeParams: Encodable, Sendable {
        struct ClientInfo: Encodable, Sendable {
            let name = AppIdentity.current.identifier
            let version: String
        }

        let protocolVersion = 1
        let clientCapabilities: [String: JSONValue] = [:]
        let clientInfo = AppIdentity.current.version.map { ClientInfo(version: $0) }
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

    private struct ACPAuthenticateParams: Encodable, Sendable {
        let methodId = "oauth-personal"
    }

    private typealias ACPConnection = RPCConnection<ACPMethod, AccountFailure>

    private func acp<Value: Sendable>(in directory: URL, timeout: Duration, isolated: Bool = false, _ body: (ACPConnection) async -> Value) async throws(AccountFailure) -> Value {
        let invocation = invocation(
            isolated ? ["acp", "--gemini-dir", directory.path(percentEncoded: false)] : ["acp"],
            in: directory,
            updating: isolated ? ["AGY_CLI_FORCE_FILE_TOKEN_STORAGE": "1"] : [:],
        )
        do {
            return try await Subprocess.run(invocation, input: .inputWriter, output: .sequence, error: .discarded) { execution in
                let input = execution.standardInputWriter
                let value = await ACPConnection.run(
                    reading: execution.standardOutput.strings(separatedBy: .unicodeScalarSequence(["\n"])).map { line in Data(line.utf8) },
                    writing: { line in _ = try await input.write(line) },
                    timeout: timeout,
                    handler: { _, _ throws(RPCError) in throw RPCError(code: ACPErrorCode.methodNotFound.rawValue, message: "Unsupported client method") },
                    failure: { failure in AccountFailure(subject: Provider.antigravity.tool, reason: failure.reason.is(\.cancelled) ? .cancelled : .rpc(failure)) },
                    body,
                )
                try await input.finish()
                return value
            }
            .closureResult
        } catch {
            throw Self.processFailure(error)
        }
    }

    // --- [AUTHENTICATION_STATUS]

    private static let authenticationCheckLimit: Duration = .seconds(4)

    private func requiresSignIn(in directory: URL) async -> Bool {
        let path = directory.path(percentEncoded: false)
        let required = try? await Task.withTimeout(Self.authenticationCheckLimit) { () async throws(AccountFailure) in
            try await acp(in: directory, timeout: Self.authenticationCheckLimit) { connection in await Self.requiresSignIn(over: connection, matching: path) }
        }
        return required ?? false
    }

    private static func requiresSignIn(over connection: ACPConnection, matching path: String) async -> Bool {
        let params = ACPInitializeParams()
        guard let initialization = try? await connection.request(.initialize, params: params, returning: ACPInitialization.self),
            initialization.protocolVersion == params.protocolVersion, initialization.agentCapabilities.sessionCapabilities?.list != nil, !Task.isCancelled
        else { return false }
        do throws(AccountFailure) {
            try await connection.request(.listSessions, params: ["cwd": path])
            return false
        } catch {
            guard case .rpc(let failure) = error.reason, failure.subject == ACPMethod.listSessions.rawValue, case .refused(let refusal) = failure.reason else { return false }
            return refusal.code == ACPErrorCode.authenticationRequired.rawValue
        }
    }

    // --- [CREDENTIALS]

    func signIn() async throws(AccountFailure) -> AntigravityLogin {
        try await inTemporaryDirectory { (directory: URL) async throws(AccountFailure) in
            try await acp(in: directory, timeout: Self.signInLimit, isolated: true) { connection in
                await Result { () async throws(AccountFailure) in
                    try await connection.request(.initialize, params: ACPInitializeParams())
                    try await connection.request(.authenticate, params: ACPAuthenticateParams())
                }
            }
            .get()
            let file = directory.appending(path: "antigravity-cli").appending(path: AntigravityLogin.filename)
            guard let document = try file.contents(), let login = try AntigravityLogin(document) else { throw AccountFailure(.antigravity, .signInRequired(.missing)) }
            return login
        }
    }

    func activate(_ account: Account, outgoing: @MainActor @Sendable (AccountIdentity) async -> UUID) async throws(AccountFailure) {
        let held = try await Self.activeLogin.read()
        if try Self.login(in: held)?.identity.isSameAccount(as: account.identity) == true { return }
        try await activate(savedLogin(for: account), over: held, outgoing: outgoing)
    }

    func activate(_ login: AntigravityLogin, outgoing: @MainActor @Sendable (AccountIdentity) async -> UUID) async throws(AccountFailure) {
        try await activate(login, over: Self.activeLogin.read(), outgoing: outgoing)
    }

    func save(_ login: AntigravityLogin, for id: UUID) async throws(AccountFailure) {
        try await login.document.write(to: privateLogin(id))
    }

    func activeIdentity() async throws(AccountFailure) -> AccountIdentity? {
        try await Self.login(in: Self.activeLogin.read())?.identity
    }

    func preserveSelection(_ account: Account) async throws(AccountFailure) -> AccountIdentity? {
        if let held = try await Self.activeLogin.read() {
            guard let active = try Self.login(in: held) else { return nil }
            if account.identity.isSameAccount(as: active.identity), try privateLogin(account.id).contents() != active.document {
                try await save(active, for: account.id)
            }
            return active.identity
        }
        let saved = try savedLogin(for: account)
        return try await withTaskCancellationShield { () async throws(AccountFailure) in
            let inserted = await Result { () async throws(AccountFailure) in try await Self.activeLogin.write(saved.password, updating: false) }
            guard let published = try await Self.activeLogin.read() else {
                try inserted.get()
                throw AccountFailure(.antigravity, .activeAccountChanged)
            }
            return try Self.login(in: published)?.identity
        }
    }

    private func activate(_ login: AntigravityLogin, over held: Data?, outgoing: @MainActor @Sendable (AccountIdentity) async -> UUID) async throws(AccountFailure) {
        if let active = try Self.login(in: held), !active.identity.isSameAccount(as: login.identity) {
            try await save(active, for: outgoing(active.identity))
        }
        try await Self.publish(login, over: held)
    }

    private static func publish(_ login: AntigravityLogin, over held: Data?) async throws(AccountFailure) {
        guard try await Self.activeLogin.read() == held else { throw AccountFailure(.antigravity, .activeAccountChanged) }
        guard !Task.isCancelled else { throw AccountFailure(.antigravity, .cancelled) }
        try await withTaskCancellationShield { () async throws(AccountFailure) in
            let password = login.password
            try await Self.activeLogin.write(password)
            guard try await Self.activeLogin.read() == password else { throw AccountFailure(.antigravity, .activeAccountChanged) }
        }
    }

    private static func login(in held: Data?) throws(AccountFailure) -> AntigravityLogin? {
        guard let held else { return nil }
        let encoded = String(decoding: held, as: UTF8.self)
        let prefix = AntigravityLogin.keyringPrefix
        guard encoded.hasPrefix(prefix), let document = Data(base64Encoded: String(encoded.dropFirst(prefix.count))) else {
            throw AccountFailure(subject: AntigravityLogin.filename, reason: .unreadable(CocoaError(.fileReadCorruptFile)))
        }
        return try AntigravityLogin(document)
    }

    private func savedLogin(for account: Account) throws(AccountFailure) -> AntigravityLogin {
        guard let document = try privateLogin(account.id).contents(), let login = try AntigravityLogin(document) else {
            throw AccountFailure(.antigravity, .signInRequired(.missing))
        }
        guard account.identity.isSameAccount(as: login.identity) else { throw AccountFailure(.antigravity, .signInRequired(.otherAccount)) }
        return login
    }

    private func privateLogin(_ id: UUID) -> URL { locations.accountDirectory(id).appending(path: AntigravityLogin.filename) }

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
