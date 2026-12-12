internal import CasePaths
internal import CryptoKit
internal import Encoding
internal import Errors
internal import Files
internal import Foundation
internal import Subprocess
internal import System

// --- [MODELS] --------------------------------------------------------------------------

nonisolated struct ClaudeOAuthToken: Sendable {
    struct Attributes: Codable, Sendable {
        let accessToken: String?
        let refreshToken: String?
        let subscriptionType: String?
        let expiresAt: Double?
        let refreshTokenExpiresAt: Double?
    }

    let document: JSONDocument<Attributes>
    let accessToken: String

    init?(_ document: JSONDocument<Attributes>) throws(DomainError<AccountReason>) {
        guard let token = document.known.accessToken else { throw .init(subject: "Claude access token", reason: .missing) }
        guard !token.isEmpty, document.known.refreshToken?.isEmpty != true else { return nil }
        (self.document, accessToken) = (document, token)
    }

    var expires: Date? { document.known.expiresAt.map { milliseconds in Date(timeIntervalSince1970: milliseconds / 1000) } }

    var refreshesSoon: Bool { expires.map { expiry in expiry < Date(timeIntervalSinceNow: 600) } ?? true }

    var loginEnds: Date? { document.known.refreshTokenExpiresAt.map { milliseconds in max(Date(timeIntervalSince1970: milliseconds / 1000), expires ?? .distantPast) } }
}

nonisolated struct ClaudeOAuthAccount: Codable, Sendable {
    let accountUuid: String?
    let emailAddress: String?
    let organizationUuid: String?
    let organizationType: String?

    func identity(plan: String?) throws(DomainError<AccountReason>) -> AccountIdentity {
        try AccountIdentity(accountID: accountUuid, organizationID: organizationUuid, email: emailAddress, plan: plan ?? organizationType)
    }
}

nonisolated struct ClaudeCredentialItem: Codable, Sendable {
    let claudeAiOauth: JSONDocument<ClaudeOAuthToken.Attributes>?
    let keychainOverflow: JSONValue?
}

nonisolated struct ClaudeAccountFile: Codable, Sendable {
    let oauthAccount: JSONDocument<ClaudeOAuthAccount>?
    let hasCompletedOnboarding: Bool?
}

nonisolated struct ClaudeCredential: Sendable {
    let token: ClaudeOAuthToken
    let account: JSONDocument<ClaudeOAuthAccount>
    let identity: AccountIdentity
}

@CasePathable nonisolated enum ClaudeStoreContent: Sendable {
    case signedOut(SignInCause)
    case unidentified(ClaudeOAuthToken)
    case credential(ClaudeCredential)

    var token: ClaudeOAuthToken? {
        switch self {
        case .signedOut: nil
        case .unidentified(let token): token
        case .credential(let credential): credential.token
        }
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

nonisolated struct ClaudeCredentialStore: Sendable {
    // --- [STATE]

    let directory: URL
    let configFile: URL
    let directoryConfigFile: URL
    let service: String
    let username: String
    let variables: [Environment.Key: String]

    init(home: URL, environment: [Environment.Key: String], username: String) {
        let defaultDirectory = home.appending(path: ".claude", directoryHint: .isDirectory)
        let configured = environment["CLAUDE_CONFIG_DIR"].flatMap { value in value.isEmpty ? nil : URL(filePath: value, directoryHint: .isDirectory) }
        let secure = (environment["CLAUDE_SECURESTORAGE_CONFIG_DIR"] ?? environment["CLAUDE_CONFIG_DIR"]).flatMap { value in value.isEmpty ? nil : value.precomposedStringWithCanonicalMapping }
        directory = secure.map { value in URL(filePath: value, directoryHint: .isDirectory) } ?? defaultDirectory
        configFile = (configured ?? home).appending(path: ".claude.json")
        directoryConfigFile = (configured ?? defaultDirectory).appending(path: ".config.json")
        service = secure.map { value in "Claude Code-credentials-" + Hex.encode(SHA256.hash(data: Data(value.utf8)).prefix(4)) } ?? "Claude Code-credentials"
        self.username = username
        variables = environment.filter { key, _ in ["CLAUDE_CONFIG_DIR", "CLAUDE_SECURESTORAGE_CONFIG_DIR"].contains(key) }
    }

    private var credentialFile: URL { directory.appending(path: ".credentials.json") }

    // --- [STORE_CONTENT]

    func read() async throws(DomainError<AccountReason>) -> ClaudeStoreContent {
        let item = try await readItem()?.known
        guard let oauth = item?.claudeAiOauth else {
            guard item?.keychainOverflow == nil else { throw .init(subject: service, reason: .sealed) }
            return .signedOut(.missing)
        }
        guard let token = try ClaudeOAuthToken(oauth) else { return .signedOut(.ended) }
        if let end = token.loginEnds, end <= .now { return .signedOut(.expired(end)) }
        guard let account = try readAccount() else { return .unidentified(token) }
        return .credential(ClaudeCredential(token: token, account: account, identity: try account.known.identity(plan: token.document.known.subscriptionType)))
    }

    func write(_ credential: ClaudeCredential, over item: JSONDocument<ClaudeCredentialItem>?) async throws(DomainError<AccountReason>) {
        try await writeOAuth(credential.token.document, over: item)
        try await writeAccount(credential.account)
    }

    // --- [ACCOUNT_FILE]

    func identity() throws(DomainError<AccountReason>) -> AccountIdentity? { try readAccount()?.known.identity(plan: nil) }

    func readAccount() throws(DomainError<AccountReason>) -> JSONDocument<ClaudeOAuthAccount>? { try Self.read(existingConfigFile)?.known.oauthAccount }

    func writeAccount(_ account: JSONDocument<ClaudeOAuthAccount>) async throws(DomainError<AccountReason>) {
        let file = existingConfigFile
        try file.deletingLastPathComponent().createDirectory()
        try await Self.runLocked([Lockfile(file.appendingPathExtension("lock"))]) { () async throws(DomainError<AccountReason>) in
            try await DomainError<AccountReason>.catching(subject: file.lastPathComponent) {
                let fields = try Self.read(file)?.fields ?? [:]
                let mode = try file.ifPresent { () throws(Errno) in try file.filePath.stat().permissions }
                try await JSONEncoder().encode(JSONDocument(fields: fields, known: ClaudeAccountFile(oauthAccount: account, hasCompletedOnboarding: true))).write(
                    to: file, permissions: mode ?? .ownerReadWrite)
            }
        }
    }

    private var existingConfigFile: URL {
        if case .success(let stat) = Result(catching: { () throws(Errno) in try directoryConfigFile.filePath.stat() }), stat.type == .regular,
            stat.size > 0 || (!stat.permissions.isDisjoint(with: [.ownerWrite, .groupWrite, .otherWrite]) && !FileManager.default.fileExists(atPath: configFile.path(percentEncoded: false)))
        {
            directoryConfigFile
        } else {
            configFile
        }
    }

    private static func read(_ file: URL) throws(DomainError<AccountReason>) -> JSONDocument<ClaudeAccountFile>? {
        try file.contents().map { data throws(DomainError<AccountReason>) in
            try DomainError<AccountReason>.catching(subject: file.lastPathComponent) { try JSONDecoder().decode(JSONDocument<ClaudeAccountFile>.self, from: data) }
        }
    }

    // --- [KEYCHAIN_ITEM]

    private static let itemSuffixes: [String] = ["", "-overflow-a", "-overflow-b"]

    private func item(_ service: String) -> KeychainItem { KeychainItem(service: service, account: username) }

    func readItem() async throws(DomainError<AccountReason>) -> JSONDocument<ClaudeCredentialItem>? {
        let password = if let held = try await item(service).read() { held } else { try credentialFile.contents() }
        return try password.map { data throws(DomainError<AccountReason>) in
            try DomainError<AccountReason>.catching(subject: "Claude credential") { try JSONDecoder().decode(JSONDocument<ClaudeCredentialItem>.self, from: data) }
        }
    }

    func writeOAuth(_ oauth: JSONDocument<ClaudeOAuthToken.Attributes>, over item: JSONDocument<ClaudeCredentialItem>?) async throws(DomainError<AccountReason>) {
        let known = ClaudeCredentialItem(claudeAiOauth: oauth, keychainOverflow: nil)
        let document = JSONDocument(fields: item?.fields ?? [:], known: known)
        try await self.item(service).write(DomainError<AccountReason>.catching(subject: "Claude credential") { try JSONEncoder().encode(document) })
        try credentialFile.remove()
    }

    func deleteItem() async throws(DomainError<AccountReason>) {
        for suffix in Self.itemSuffixes { try await item(service + suffix).delete() }
        try credentialFile.remove()
    }

    func moveItems(to destination: Self) async throws(DomainError<AccountReason>) -> Bool {
        var moved = false
        for suffix in Self.itemSuffixes {
            let (source, target) = (item(service + suffix), destination.item(destination.service + suffix))
            guard let held = try await source.read() else { continue }
            if try await target.read() == nil {
                try await target.write(held)
                guard try await target.read() == held else { throw .init(subject: target.service, reason: .missing) }
                moved = true
            }
            try await source.delete()
        }
        return moved
    }

    // --- [LOCKS]

    static func storageWriteLockfile(in directory: URL) -> URL { directory.appending(path: ".storage-write.lock") }

    static func withLock<Value: Sendable>(directories: [URL], _ body: @escaping @Sendable () async throws(DomainError<AccountReason>) -> Value) async throws(DomainError<AccountReason>) -> Value {
        let lockfiles = try Set(directories).sorted { first, second in first.path(percentEncoded: false) < second.path(percentEncoded: false) }.map { directory throws(DomainError<AccountReason>) in
            try directory.createDirectory()
            return try DomainError<AccountReason>.catching(subject: directory.lastPathComponent) {
                let canonical = try directory.canonical()
                return [directory.appending(path: ".oauth_refresh.lock"), canonical.appendingPathExtension("lock")].map { url in Lockfile(url, stale: .seconds(60), update: .seconds(5)) } + [
                    Lockfile(storageWriteLockfile(in: directory), stale: .seconds(15))
                ]
            }
        }
        return try await runLocked(lockfiles.flatMap(\.self), body)
    }

    private static func runLocked<Value: Sendable>(
        _ lockfiles: [Lockfile], _ body: @escaping @Sendable () async throws(DomainError<AccountReason>) -> Value
    ) async throws(DomainError<AccountReason>) -> Value {
        let (outcome, released): (Result<Value, DomainError<AccountReason>>, AggregateError<DomainError<FileReason>>?)
        do throws(AggregateError<DomainError<FileReason>>) { (outcome, released) = try await Lockfile.withLocks(lockfiles, within: .seconds(10), body) } catch { throw .init(lockErrors: error) }
        return switch (outcome, released) {
        case (.success(let value), .none): value
        case (.success, .some(let errors)): throw .init(lockErrors: errors)
        case (.failure(let error), .none): throw error
        case (.failure(let error), .some(let errors)): throw error.releasing(.failure(DomainError<AccountReason>(lockErrors: errors)))
        }
    }
}
