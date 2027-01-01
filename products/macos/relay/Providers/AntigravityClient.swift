internal import CasePathsCore
internal import Concurrency
internal import Encoding
internal import Files
internal import Foundation
internal import Hosting
internal import JSONRPC
internal import Processes
internal import Subprocess
internal import System

// --- [TYPES] ---------------------------------------------------------------------------

nonisolated struct AntigravityLogin: ProviderLogin {
    private struct Fields: Decodable {
        struct Token: Decodable {
            let refreshToken: String?
            let expiry: AccountUsage.Reported<Date>?
        }

        let idTokenEmail: String?
        let token: Token?
    }

    private static let keyringPrefix = "go-keyring-base64:"

    let document: Data
    let refreshToken: String
    let identity: AccountIdentity
    let renewed: Date?

    init?(_ document: Data) throws(AccountError) {
        let fields = try AccountError.catching { try JSONDecoder.snakeCase.decode(Fields.self, from: document) }
        switch fields.token?.refreshToken {
        case let token? where !token.isEmpty:
            identity = try AccountIdentity(accountID: fields.idTokenEmail?.lowercased(), organizationID: nil, email: fields.idTokenEmail, plan: nil)
            (self.document, refreshToken, renewed) = (document, token, fields.token?.expiry?.value)
        default: return nil
        }
    }

    init?(password: Data, of item: KeychainItem) throws(AccountError) {
        let encoded = String(decoding: password, as: UTF8.self)
        switch encoded.hasPrefix(Self.keyringPrefix) ? Data(base64Encoded: String(encoded.dropFirst(Self.keyringPrefix.count))) : nil {
        case let document?: try self.init(document)
        case nil: throw AccountError.keychainItemUnreadable(item)
        }
    }

    var password: Data { Data((Self.keyringPrefix + document.base64EncodedString()).utf8) }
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

        let window: OpenEnum<Window>?
        let remainingFraction: Double?
        let resetTime: Date?
        let disabled: Bool?
    }

    let command: Command

    func usage(observedAt: Date) throws(AccountError) -> AccountUsage {
        let reported = command.data.groups.lazy.flatMap { group in
            let name = group.name.replacing(#/\s+models$/#.ignoresCase(), with: "")
            return group.buckets.lazy.filter { $0.disabled != true }.compactMap { bucket in bucket.remainingFraction.map { (group.name, name, bucket, $0) } }
        }
        let scale = RateLimitWindow.validPercent.upperBound
        let windows = try reported.mapCollectingErrors { group, name, bucket, remaining throws(AccountError) in
            try RateLimitWindow(
                kind: .init(.metered(group), minutes: bucket.window?.known?.minutes), percent: scale - remaining * scale,
                resetsAt: bucket.resetTime.flatMap { time in time.timeIntervalSince1970 == 0 ? nil : time }, observedAt: observedAt, bucketName: name)
        }
        return try AccountUsage(.antigravity, reporting: windows)
    }
}

actor AntigravityClient: ProviderClient {
    fileprivate struct ACPInitializeParams: Encodable, Sendable {
        struct ClientInfo: Encodable, Sendable {
            let name = AppIdentity.current.identifier
            let version: String
        }

        let protocolVersion = 1
        let clientCapabilities: [String: JSONValue] = [:]
        let clientInfo = AppIdentity.current.version.map { ClientInfo(version: $0) }
    }

    fileprivate struct ACPAuthenticateParams: Encodable, Sendable { let methodId = "oauth-personal" }

    nonisolated static let provider: Provider = .antigravity
    private static let activeItem = KeychainItem(service: "gemini", account: "antigravity")

    var remembered: AntigravityLogin?
    private let locations: FileLocations
    private let tool: ProviderTool

    init(locations: FileLocations, environment: [Subprocess.Environment.Key: String]) {
        self.locations = locations
        tool = ProviderTool(Self.provider, .name("agy"), environment: environment.merging(["AGY_CLI_DISABLE_AUTO_UPDATE": "true"]) { _, disabled in disabled })
    }

    private static func dataDirectory(in home: URL) -> URL { home.appending(path: ".gemini/antigravity-cli", directoryHint: .isDirectory) }
    private static func loginFile(in home: URL) -> URL { dataDirectory(in: home).appending(path: "antigravity-oauth-token") }

    private static func isolation(in home: URL) throws(AccountError) -> [Subprocess.Environment.Key: String?] {
        let directory = try AccountError.catching {
            try home.createDirectory(permissions: .ownerReadWriteExecute)
            return try home.localPath.string
        }
        return ["HOME": directory, "AGY_CLI_FORCE_FILE_TOKEN_STORAGE": "1"]
    }

    private func home(of store: LoginStore) -> URL { store.resolve(active: locations.home, saved: locations.antigravityHome) }

    // --- [STORES]

    func read(_ store: LoginStore) async throws(AccountError) -> StoredLogin<AntigravityLogin> {
        let login: AntigravityLogin? =
            switch store == .active ? try await Self.activeItem.read() : nil {
            case let password?: try AntigravityLogin(password: password, of: Self.activeItem)
            case nil: try AccountError.catching { try Self.loginFile(in: home(of: store)).contents() }.flatMap(AntigravityLogin.init)
            }
        return login.map(StoredLogin.held) ?? .ended(.missing, of: nil)
    }

    func write(_ login: AntigravityLogin, to store: LoginStore) async throws(AccountError) {
        let file = Self.loginFile(in: home(of: store))
        try AccountError.checkCancellation()
        try await withTaskCancellationShield { () async throws(AccountError) in
            switch store {
            case .active: try await Self.activeItem.write(login.password)
            case .saved: break
            }
            try await file.write(login.document)
        }
    }

    func activeLoginChanges() async throws(AccountError) -> [any AsyncSequence<Void, any Error> & Sendable] {
        [
            FileEvent.contentChanges(of: Self.loginFile(in: locations.home)),
            FileEvent.changes(of: try await KeychainItem.userKeychains(), latency: .seconds(1)) { () async throws(AccountError) in try await Self.activeItem.read() }
        ]
    }

    // --- [SIGN_IN]

    func authenticate(id: UUID, as _: AccountIdentity?) async throws(AccountError) {
        let home = locations.antigravityHome(id)
        let resolved = try await tool.resolved(at: tool.resolvedExecutable())
        let connection = try resolved.connection(["acp"], Self.isolation(in: home), in: home, options: .init(timeout: ProviderTool.signInLimit))
        try await connection.run { connection async throws(AccountError) in
            try await connection.request(.initialize, ACPInitializeParams())
            try await connection.request(.authenticate, ACPAuthenticateParams())
        }
    }

    func endLogin(of _: Account, in store: LoginStore) async throws(AccountError) {
        switch store {
        case .active: try await tool.run(["logout"], in: locations.home, output: .discarded)
        case .saved: _ = try AccountError.catching { try Self.loginFile(in: home(of: store)).remove() }
        }
    }

    // --- [USAGE]

    func usage(of account: Account, in store: LoginStore) async throws(AccountError) -> @Sendable () async throws(AccountError) -> (AccountIdentity, AccountUsage) {
        let login = try await read(store).login(of: account, in: store)
        let saved = LoginStore.saved(account.id)
        switch store {
        case .active where try await read(saved).held?.refreshToken != login.refreshToken: try await write(login, to: saved)
        case .active, .saved: break
        }
        let home = home(of: saved)
        return { () async throws(AccountError) in (account.identity, try await self.report(in: home)) }
    }

    private func report(in home: URL) async throws(AccountError) -> AccountUsage {
        try AccountError.checkCancellation()
        let directory = Self.dataDirectory(in: home)
        let log = directory.appending(path: "cli.log")
        try AccountError.catching {
            try directory.appending(path: "log", directoryHint: .isDirectory).remove()
            try log.remove()
        }
        do throws(AccountError) {
            let printed = try await tool.run(["usage", "--json"], try Self.isolation(in: home), in: home, output: .data(limit: Configuration.outputByteLimit))
            return try AccountError.catching { try JSONDecoder.snakeCase.decode(AntigravityUsageReport.self, from: printed) }.usage(observedAt: Date())
        } catch where !Task.isCancelled && error.cause[case: \.process]?.is(\.exit) == true {
            switch Result(catching: { () throws(FileError) in try log.contents() }) {
            case .success(let log?) where String(decoding: log, as: UTF8.self).contains("\"invalid_grant\""): throw error.replacingCause(with: .signInRequired(.antigravity, .ended))
            case .success: throw error
            case .failure(let unread): throw error.adding([AccountError(unread)])
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

nonisolated extension RemoteMethod<AntigravityClient.ACPInitializeParams, JSONValue> { fileprivate static var initialize: Self { "initialize" } }
nonisolated extension RemoteMethod<AntigravityClient.ACPAuthenticateParams, JSONValue> { fileprivate static var authenticate: Self { "authenticate" } }
