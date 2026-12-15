internal import Applications
internal import Encoding
internal import Files
internal import Foundation
internal import Hosting
internal import JSONRPC
internal import Processes
internal import Subprocess
internal import System

// --- [MODELS] --------------------------------------------------------------------------

private nonisolated struct AntigravityLogin: Sendable {
    private struct Fields: Decodable {
        struct Token: Decodable { let refreshToken: String? }

        let idTokenEmail: String?
        let token: Token?
    }

    private static let keyringPrefix = "go-keyring-base64:"
    private static let decoder = JSONDecoder(dateDecodingStrategy: .iso8601, keyDecodingStrategy: .convertFromSnakeCase)

    let document: Data
    let refreshToken: String
    let identity: AccountIdentity

    var password: Data { Data((Self.keyringPrefix + document.base64EncodedString()).utf8) }

    init?(_ document: Data) throws(AccountError) {
        let fields = try AccountError.catching { try Self.decoder.decode(Fields.self, from: document) }
        switch fields.token?.refreshToken {
        case let token? where !token.isEmpty:
            identity = try AccountIdentity(accountID: fields.idTokenEmail?.lowercased(), organizationID: nil, email: fields.idTokenEmail, plan: nil)
            (self.document, refreshToken) = (document, token)
        default: return nil
        }
    }

    init?(password: Data, of item: KeychainItem) throws(AccountError) {
        let encoded = String(decoding: password, as: UTF8.self)
        switch encoded.hasPrefix(Self.keyringPrefix) ? Data(base64Encoded: String(encoded.dropFirst(Self.keyringPrefix.count))) : nil {
        case let document?: try self.init(document)
        case nil: throw AccountError(.keychainItemUnreadable(item))
        }
    }
}

nonisolated struct AntigravityUsageReport: Decodable, Sendable {
    struct Command: Decodable, Sendable { let data: Quota }

    struct Quota: Decodable, Sendable { let groups: [Group] }

    struct Group: Decodable, Sendable {
        let name: String
        let buckets: [Bucket]
    }

    struct Bucket: Decodable, Sendable {
        enum Window: String, Sendable {
            case weekly
            case fiveHour = "5h"

            var minutes: Int {
                switch self {
                case .weekly: RateLimitKind.weeklyMinutes
                case .fiveHour: 5 * 60
                }
            }
        }

        let window: Lenient<Window>?
        let remainingFraction: Double?
        let resetTime: Date?
        let disabled: Bool?
    }

    private static let decoder = JSONDecoder(dateDecodingStrategy: .iso8601, keyDecodingStrategy: .convertFromSnakeCase)

    let command: Command

    static func decode(_ data: Data) throws(AccountError) -> Self { try AccountError.catching { try decoder.decode(Self.self, from: data) } }

    func usage(observedAt: Date) throws(AccountError) -> AccountUsage {
        let reported = command.data.groups.flatMap { group in
            group.buckets.compactMap { bucket in bucket.disabled == true ? nil : bucket.remainingFraction.map { remaining in (group: group.name, bucket: bucket, remaining: remaining) } }
        }
        switch reported.first {
        case nil: throw AccountError(.usageUnavailable(.antigravity))
        case .some:
            return try AccountUsage(windows: reported, ordinaryUsageAllowed: nil, observedAt: observedAt, signInExpiresAt: nil) { entry throws(AccountError) in
                let window: AntigravityUsageReport.Bucket.Window? =
                    switch entry.bucket.window {
                    case .known(let window): window
                    case .unknown, nil: nil
                    }
                return try RateLimitWindow(
                    kind: .metered(id: entry.group, minutes: window?.minutes), percent: 100 - entry.remaining * 100,
                    resetsAt: entry.bucket.resetTime.flatMap { time in time.timeIntervalSince1970 == 0 ? nil : time })
            }
        }
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

nonisolated struct AntigravityClient: ProviderClient {
    // --- [STATE]

    private static let usageLimit: Duration = .seconds(30)
    private static let signInLimit: Duration = .seconds(300)
    private static let activeItem = KeychainItem(service: "gemini", account: "antigravity")

    private let locations: FileLocations
    private let environment: [Subprocess.Environment.Key: String]

    init(locations: FileLocations, environment: [Subprocess.Environment.Key: String]) { (self.locations, self.environment) = (locations, environment) }

    var activeLoginFile: URL { Self.loginFile(in: locations.home) }

    private static func dataDirectory(in home: URL) -> URL { home.appending(path: ".gemini/antigravity-cli", directoryHint: .isDirectory) }
    private static func loginFile(in home: URL) -> URL { dataDirectory(in: home).appending(path: "antigravity-oauth-token") }

    // --- [ACTIVE_ACCOUNT]

    private func activeLogin() async throws(AccountError) -> AntigravityLogin? {
        switch try await Self.activeItem.read() {
        case let password?: try AntigravityLogin(password: password, of: Self.activeItem)
        case nil: try activeLoginFile.contents().flatMap(AntigravityLogin.init)
        }
    }

    private func savedLogin(for account: Account) throws(AccountError) -> AntigravityLogin {
        switch try Self.loginFile(in: locations.antigravityHome(account.id)).contents().flatMap(AntigravityLogin.init) {
        case let login? where login.identity.isSameAccount(as: account.identity): login
        case .some: throw AccountError(.signInRequired(.antigravity, .otherAccount))
        case nil: throw AccountError(.signInRequired(.antigravity, .missing))
        }
    }

    private func save(_ login: AntigravityLogin, for id: UUID) async throws(AccountError) { try await login.document.write(to: Self.loginFile(in: locations.antigravityHome(id))) }

    private func publish(_ login: AntigravityLogin) async throws(AccountError) {
        try await withTaskCancellationShield { () async throws(AccountError) in
            try await Self.activeItem.write(login.password)
            try await login.document.write(to: activeLoginFile)
        }
    }

    func activeIdentity(active _: Account?) async throws(AccountError) -> AccountIdentity? { try await activeLogin()?.identity }

    // --- [SWITCHES]

    func activate(_ account: Account, outgoing: Account?) async throws(AccountError) -> AccountIdentity {
        switch (try await activeLogin(), outgoing) {
        case (let current?, _) where current.identity.isSameAccount(as: account.identity): return current.identity
        case (let current?, let outgoing?) where current.identity.isSameAccount(as: outgoing.identity): try await save(current, for: outgoing.id)
        case (nil, _): break
        case (.some, _): throw AccountError(.activeAccountChanged(.antigravity))
        }
        let incoming = try savedLogin(for: account)
        try await publish(incoming)
        return incoming.identity
    }

    func relaunchApplications(using account: Account) async throws(AccountError) -> [RunningApplication] {
        try await Provider.antigravity.relaunchDesktop { () async throws(AccountError) in
            switch try await activeLogin() {
            case let current? where current.identity.isSameAccount(as: account.identity): break
            default:
                try AccountError.catching { try Task.checkCancellation() }
                try await publish(savedLogin(for: account))
            }
        }
    }

    // --- [SIGN_IN]

    private enum ACPMethod: String, Sendable {
        case initialize
        case authenticate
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

    private struct ACPAuthenticateParams: Encodable, Sendable { let methodId = "oauth-personal" }

    func signIn(id: UUID, as _: AccountIdentity?) async throws(AccountError) -> AccountIdentity {
        let home = locations.antigravityHome(id)
        let executable = try await Result { () async throws(SubprocessError) in try await Self.executable.resolveExecutablePath(in: .custom(environment)) }.mapError { failure in
            AccountError(.antigravity, child: ProcessError(.subprocess(failure)))
        }.get()
        let invocation = try invocation(["acp"], in: home, executable: .path(executable))
        let response = try await Connection<ACPMethod, AccountError>.open(
            to: .process(invocation), timeout: Self.signInLimit, handler: { _, _ throws(JSONRPCError) in throw JSONRPCError(.refused(.init(code: -32601, message: "Unsupported client method"))) },
            failure: { failure in AccountError(AccountError.reason(classifying: failure)) },
            { connection in
                await Result { () async throws(AccountError) in
                    try await connection.request(.initialize, params: ACPInitializeParams())
                    try await connection.request(.authenticate, params: ACPAuthenticateParams())
                }
            })
        try response.value.get()
        return switch try Self.loginFile(in: home).contents().flatMap(AntigravityLogin.init) {
        case let login?: login.identity
        case nil: throw AccountError(.signInRequired(.antigravity, .missing))
        }
    }

    func renew(_ account: Account, in store: LoginStore, from id: UUID) async throws(AccountError) {
        let renewed = try savedLogin(for: Account(id: id, provider: .antigravity, identity: account.identity))
        try await save(renewed, for: account.id)
        switch store {
        case .active: try await publish(renewed)
        case .saved: break
        }
    }

    func signOut(_: Account, in store: LoginStore) async throws(AccountError) {
        switch store {
        case .active: _ = try await output(of: invocation(["logout"]), within: Self.usageLimit)
        case .saved: break
        }
    }

    func deletePrivateStore(id: UUID) throws(AccountError) { try locations.antigravityHome(id).remove() }

    // --- [USAGE]

    func usage(of account: Account, in store: LoginStore) async throws(AccountError) -> @Sendable () async throws(AccountError) -> (AccountIdentity, AccountUsage) {
        let home = locations.antigravityHome(account.id)
        switch store == .active ? try await activeLogin() : nil {
        case let current? where current.identity.isSameAccount(as: account.identity):
            switch try Self.loginFile(in: home).contents().flatMap(AntigravityLogin.init)?.refreshToken {
            case current.refreshToken: break
            default: try await save(current, for: account.id)
            }
        case .some: throw AccountError(.activeAccountChanged(.antigravity))
        case nil: _ = try savedLogin(for: account)
        }
        return { () async throws(AccountError) in (account.identity, try await report(in: home)) }
    }

    private func report(in home: URL) async throws(AccountError) -> AccountUsage {
        let directory = Self.dataDirectory(in: home)
        try directory.appending(path: "log", directoryHint: .isDirectory).remove()
        do throws(AccountError) { return try AntigravityUsageReport.decode(await output(of: invocation(["usage", "--json"], in: home), within: Self.usageLimit)).usage(observedAt: Date()) } catch {
            let log = try directory.appending(path: "cli.log").contents().map { data in String(decoding: data, as: UTF8.self) }
            throw log?.contains("\"invalid_grant\"") == true && !error.isCancellation ? AccountError(.signInRequired(.antigravity, .ended)) : error
        }
    }

    // --- [PROCESSES]

    private static let executable: Executable = .name("agy")

    private func invocation(_ arguments: Arguments, in home: URL? = nil, executable: Executable = Self.executable) throws(AccountError) -> Configuration {
        try home?.createDirectory(permissions: .ownerReadWriteExecute)
        let isolation: [Subprocess.Environment.Key: String?] = home.map { home in ["HOME": home.filePath.string, "AGY_CLI_FORCE_FILE_TOKEN_STORAGE": "1"] } ?? [:]
        return Configuration(
            executable: executable, arguments: arguments, environment: .custom(environment).updating(isolation.merging(["AGY_CLI_DISABLE_AUTO_UPDATE": "true"]) { isolated, _ in isolated }),
            workingDirectory: (home ?? locations.home).filePath, platformOptions: .session(shutDownWithin: .seconds(1)))
    }

    private func output(of invocation: Configuration, within limit: Duration) async throws(AccountError) -> Data {
        do throws(ProcessError) {
            return try await invocation.run(input: .none, output: .data(limit: Configuration.outputByteLimit), error: .string(limit: Configuration.outputByteLimit), within: limit) { _ in }
                .standardOutput
        } catch { throw AccountError(.antigravity, child: error) }
    }
}
