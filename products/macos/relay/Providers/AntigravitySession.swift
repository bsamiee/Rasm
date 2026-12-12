internal import Applications
internal import CasePathsCore
internal import Concurrency
internal import Encoding
internal import Errors
internal import Files
internal import Foundation
internal import Logging
internal import Processes
internal import RPC
internal import Subprocess
internal import System
internal import Telemetry

// --- [MODELS] --------------------------------------------------------------------------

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

    init?(_ document: Data) throws(DomainError<AccountReason>) {
        let fields = try DomainError<AccountReason>.catching(subject: Self.filename) { try JSONDecoder().decode(Fields.self, from: document) }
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

    func driver(observations: AntigravityObservation) -> ProviderDriver {
        ProviderDriver(
            activeIdentity: { _ async throws(DomainError<AccountReason>) in try await activeIdentity() },
            activate: { account, _, outgoing async throws(DomainError<AccountReason>) in
                try await activate(account, outgoing: outgoing)
                return account.identity
            }, signIn: { _ async throws(DomainError<AccountReason>) in .antigravity(try await signIn()) },
            signOut: { account, _ async throws(DomainError<AccountReason>) in try await observations.forget(account.identity) },
            deletePrivateStore: { id async throws(DomainError<AccountReason>) in try privateLogin(id).remove() }, usage: .statusLine)
    }

    // --- [READING]

    func reading() async throws(DomainError<AccountReason>) -> AntigravityReading {
        try await inTemporaryDirectory { (directory: URL) async throws(DomainError<AccountReason>) in
            do throws(DomainError<AccountReason>) { return try await reading(in: directory) } catch {
                guard !Task.isCancelled else { throw .init(.antigravity, .cancelled) }
                switch error.reason {
                case .timedOut, .usageUnavailable:
                    let requiresSignIn = await requiresSignIn(in: directory)
                    guard !Task.isCancelled else { throw .init(.antigravity, .cancelled) }
                    guard !requiresSignIn else { throw .init(.antigravity, .signInRequired(.missing)) }
                default: break
                }
                throw error
            }
        }
    }

    private func reading(in directory: URL) async throws(DomainError<AccountReason>) -> AntigravityReading {
        let settings = directory.appending(path: "settings.json")
        let frame = directory.appending(path: "status")
        return try await DomainError<AccountReason>.catching(subject: Provider.antigravity.name) {
            let document: [String: JSONValue] = [
                "statusLine": .object([
                    "enabled": .bool(true),
                    "command": .string(
                        #"""
                        frame="$RELAY_ANTIGRAVITY_STATUS_DIR/status"
                        /bin/cat > "$frame.$$" && /bin/mv -f "$frame.$$" "$frame"
                        """#)
                ]), "title": .object(["enabled": .bool(false)])
            ]
            try settings.writeAtomically(JSONEncoder().encode(document))
            let watched = try FileDescriptor.open(directory.filePath, .readOnly, options: [.eventOnly, .closeOnExec])
            defer { try? watched.close() }
            let terminal = try Terminal()
            defer { _ = terminal.primary }
            guard let secondary = terminal.secondary else { throw DomainError<AccountReason>(.antigravity, .usageUnavailable) }
            let invocation = invocation(
                ["--settings", settings.path(percentEncoded: false)], in: directory, updating: ["TERM": "xterm-256color", "RELAY_ANTIGRAVITY_STATUS_DIR": directory.path(percentEncoded: false)])
            return try await Task.withTimeout(Self.readLimit, expired: DomainError<AccountReason>(.antigravity, .timedOut(Self.readLimit))) { () async throws(DomainError<AccountReason>) in
                try await Task.race { () async throws(DomainError<AccountReason>) in
                    let first = try await Self.waitForReading(frame, watching: watched, includesPlan: false)
                    guard first.identity.plan == nil else { return first }
                    return try await Task.withTimeout(Self.planGrace) { () async throws(DomainError<AccountReason>) in try await Self.waitForReading(frame, watching: watched, includesPlan: true) }
                        ?? first
                } against: { () async throws(DomainError<AccountReason>) in
                    do throws(DomainError<ProcessReason>) {
                        try await invocation.run(input: .fileDescriptor(secondary, closeAfterSpawningProcess: false), output: .discarded, error: .discarded, subject: Provider.antigravity.tool) { _ in
                        }
                    } catch { throw Self.processFailure(error) }
                    guard let reading = try Self.reading(from: frame) else { throw .init(.antigravity, .usageUnavailable) }
                    return reading
                }
            }
        }
    }

    private static func waitForReading(_ frame: URL, watching directory: FileDescriptor, includesPlan: Bool) async throws(DomainError<AccountReason>) -> AntigravityReading {
        try await DomainError<AccountReason>.catching(subject: Provider.antigravity.name) {
            let stream = try FileEvent.events(of: directory, eventMask: .write)
            for await _ in stream {
                if Task.isCancelled { break }
                if let reading = try reading(from: frame), !includesPlan || reading.identity.plan != nil { return reading }
            }
            throw DomainError<AccountReason>(.antigravity, .cancelled)
        }
    }

    private static func reading(from frame: URL) throws(DomainError<AccountReason>) -> AntigravityReading? {
        guard let data = try frame.contents() else { return nil }
        return try AntigravityReading.decode(data, observedAt: Date())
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
            struct SessionCapabilities: Decodable { let list: [String: JSONValue]? }

            let sessionCapabilities: SessionCapabilities?
        }

        let protocolVersion: Int
        let agentCapabilities: AgentCapabilities
    }

    private struct ACPAuthenticateParams: Encodable, Sendable { let methodId = "oauth-personal" }

    private func acp<Value: Sendable>(
        in directory: URL, timeout: Duration, isolated: Bool = false,
        _ body: @escaping @Sendable (RPCConnection<ACPMethod, DomainError<AccountReason>>) async throws(DomainError<AccountReason>) -> Value
    ) async throws(DomainError<AccountReason>) -> Value {
        var invocation = invocation(isolated ? ["acp", "--gemini-dir", directory.filePath.string] : ["acp"], in: directory, updating: isolated ? ["AGY_CLI_FORCE_FILE_TOKEN_STORAGE": "1"] : [:])
        do throws(SubprocessError) { invocation.executable = .path(try await invocation.executable.resolveExecutablePath(in: invocation.environment)) } catch { throw Self.processFailure(error) }
        let response = try await RPCConnection<ACPMethod, DomainError<AccountReason>>.runProcess(
            invocation, timeout: timeout, handler: { _, _ throws(JSONRPCError) in throw JSONRPCError(code: ACPErrorCode.methodNotFound.rawValue, message: "Unsupported client method") },
            failure: { failure in DomainError<AccountReason>(subject: Provider.antigravity.tool, reason: failure.reason.is(\.cancelled) ? .cancelled : .rpc(failure)) }
        ) { connection in await Result { () async throws(DomainError<AccountReason>) in try await body(connection) } }
        return try response.value.get()
    }

    // --- [AUTHENTICATION_STATUS]

    private static let authenticationCheckLimit: Duration = .seconds(4)

    private func requiresSignIn(in directory: URL) async -> Bool {
        do throws(DomainError<AccountReason>) {
            return try await Task.withTimeout(Self.authenticationCheckLimit, expired: DomainError<AccountReason>(.antigravity, .timedOut(Self.authenticationCheckLimit))) {
                () async throws(DomainError<AccountReason>) in
                try await acp(in: directory, timeout: Self.authenticationCheckLimit) { connection throws(DomainError<AccountReason>) in
                    let params = ACPInitializeParams()
                    let initialization = try await connection.request(.initialize, params: params, returning: ACPInitialization.self)
                    guard initialization.protocolVersion == params.protocolVersion, initialization.agentCapabilities.sessionCapabilities?.list != nil, !Task.isCancelled else { return false }
                    try await connection.request(.listSessions, params: ["cwd": directory.filePath.string])
                    return false
                }
            }
        } catch {
            if case .rpc(let failure) = error.reason, failure.subject == ACPMethod.listSessions.rawValue, case .refused(let refusal) = failure.reason,
                refusal.code == ACPErrorCode.authenticationRequired.rawValue
            {
                return true
            }
            if !error.isCancellation { Logger(label: String(reflecting: Self.self)).error("Antigravity authentication check failed", error: error) }
            return false
        }
    }

    // --- [CREDENTIALS]

    func signIn() async throws(DomainError<AccountReason>) -> AntigravityLogin {
        try await inTemporaryDirectory { (directory: URL) async throws(DomainError<AccountReason>) in
            try await acp(in: directory, timeout: Self.signInLimit, isolated: true) { connection throws(DomainError<AccountReason>) in
                try await connection.request(.initialize, params: ACPInitializeParams())
                try await connection.request(.authenticate, params: ACPAuthenticateParams())
            }
            let file = directory.appending(path: "antigravity-cli").appending(path: AntigravityLogin.filename)
            guard let document = try file.contents(), let login = try AntigravityLogin(document) else { throw .init(.antigravity, .signInRequired(.missing)) }
            return login
        }
    }

    func activate(_ account: Account, outgoing: @MainActor @Sendable (AccountIdentity) async -> UUID) async throws(DomainError<AccountReason>) {
        let held = try await Self.activeLogin.read()
        if try Self.login(in: held)?.identity.isSameAccount(as: account.identity) == true { return }
        try await activate(savedLogin(for: account), over: held, outgoing: outgoing)
    }

    func activate(_ login: AntigravityLogin, outgoing: @MainActor @Sendable (AccountIdentity) async -> UUID) async throws(DomainError<AccountReason>) {
        try await activate(login, over: Self.activeLogin.read(), outgoing: outgoing)
    }

    func save(_ login: AntigravityLogin, for id: UUID) async throws(DomainError<AccountReason>) { try await login.document.write(to: privateLogin(id)) }

    func activeIdentity() async throws(DomainError<AccountReason>) -> AccountIdentity? { try await Self.login(in: Self.activeLogin.read())?.identity }

    func preserveSelection(_ account: Account) async throws(DomainError<AccountReason>) -> AccountIdentity? {
        if let held = try await Self.activeLogin.read() {
            guard let active = try Self.login(in: held) else { return nil }
            if account.identity.isSameAccount(as: active.identity), try privateLogin(account.id).contents() != active.document { try await save(active, for: account.id) }
            return active.identity
        }
        let saved = try savedLogin(for: account)
        return try await withTaskCancellationShield { () async throws(DomainError<AccountReason>) in
            let inserted = await Result { () async throws(DomainError<AccountReason>) in try await Self.activeLogin.write(saved.password, updating: false) }
            guard let published = try await Self.activeLogin.read() else {
                try inserted.get()
                throw .init(.antigravity, .activeAccountChanged)
            }
            return try Self.login(in: published)?.identity
        }
    }

    private func activate(_ login: AntigravityLogin, over held: Data?, outgoing: @MainActor @Sendable (AccountIdentity) async -> UUID) async throws(DomainError<AccountReason>) {
        if let active = try Self.login(in: held), !active.identity.isSameAccount(as: login.identity) { try await save(active, for: outgoing(active.identity)) }
        try await Self.publish(login, over: held)
    }

    private static func publish(_ login: AntigravityLogin, over held: Data?) async throws(DomainError<AccountReason>) {
        guard try await Self.activeLogin.read() == held else { throw .init(.antigravity, .activeAccountChanged) }
        guard !Task.isCancelled else { throw .init(.antigravity, .cancelled) }
        try await withTaskCancellationShield { () async throws(DomainError<AccountReason>) in
            let password = login.password
            do throws(DomainError<AccountReason>) { try await Self.activeLogin.write(password, updating: held != nil) } catch {
                guard try await Self.activeLogin.read() == held else { throw .init(.antigravity, .activeAccountChanged) }
                throw error
            }
            guard try await Self.activeLogin.read() == password else { throw .init(.antigravity, .activeAccountChanged) }
        }
    }

    private static func login(in held: Data?) throws(DomainError<AccountReason>) -> AntigravityLogin? {
        guard let held else { return nil }
        let encoded = String(decoding: held, as: UTF8.self)
        let prefix = AntigravityLogin.keyringPrefix
        guard encoded.hasPrefix(prefix), let document = Data(base64Encoded: String(encoded.dropFirst(prefix.count))) else {
            throw .init(subject: AntigravityLogin.filename, reason: .unreadable(CocoaError(.fileReadCorruptFile) as NSError))
        }
        return try AntigravityLogin(document)
    }

    private func savedLogin(for account: Account) throws(DomainError<AccountReason>) -> AntigravityLogin {
        guard let document = try privateLogin(account.id).contents(), let login = try AntigravityLogin(document) else { throw .init(.antigravity, .signInRequired(.missing)) }
        guard account.identity.isSameAccount(as: login.identity) else { throw .init(.antigravity, .signInRequired(.otherAccount)) }
        return login
    }

    private func privateLogin(_ id: UUID) -> URL { locations.accountDirectory(id).appending(path: AntigravityLogin.filename) }

    // --- [PROCESSES]

    private func inTemporaryDirectory<Value>(_ work: (URL) async throws(DomainError<AccountReason>) -> Value) async throws(DomainError<AccountReason>) -> Value {
        do {
            try Task.checkCancellation()
            return try await URL.withTemporaryDirectory(work)
        } catch let error as AggregateError<any Error> {
            let operation = DomainError<AccountReason>(subject: Provider.antigravity.name, error.first)
            guard let cleanup = AggregateError(error.remaining) else { throw operation }
            throw operation.releasing(.failure(DomainError<AccountReason>(.antigravity, .filesystem(cleanup as NSError))))
        } catch { throw .init(subject: Provider.antigravity.name, error) }
    }

    private func invocation(_ arguments: [String], in directory: URL, updating overrides: [Subprocess.Environment.Key: String?] = [:]) -> Configuration {
        Configuration(
            executable: .name("agy"), arguments: Arguments(arguments + ["--log-file", "/dev/null"]), environment: .custom(environment).updating(overrides), workingDirectory: directory.filePath,
            platformOptions: .session(shutDownWithin: .seconds(1)))
    }

    private static func processFailure(_ error: any Error) -> DomainError<AccountReason> {
        switch error {
        case _ where Task.isCancelled, is CancellationError: DomainError<AccountReason>(.antigravity, .cancelled)
        case let failure as DomainError<AccountReason>: failure
        default: DomainError<AccountReason>(.antigravity, child: DomainError<ProcessReason>(subject: Provider.antigravity.tool, error))
        }
    }
}
