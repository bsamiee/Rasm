internal import AsyncAlgorithms
internal import CasePaths
internal import Concurrency
internal import CryptoKit
internal import Encoding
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

    init?(_ document: JSONDocument<Attributes>) throws(AccountError) {
        switch document.known.accessToken {
        case nil: throw AccountError(.accessTokenMissing)
        case let token? where token.isEmpty || document.known.refreshToken?.isEmpty == true: return nil
        case let token?: (self.document, accessToken) = (document, token)
        }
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

    func identity(plan: String?) throws(AccountError) -> AccountIdentity {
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

    func read() async throws(AccountError) -> ClaudeStoreContent { try content(of: await readItem()) }

    func content(of document: JSONDocument<ClaudeCredentialItem>?) throws(AccountError) -> ClaudeStoreContent {
        let item = document?.known
        let oauth = item?.claudeAiOauth
        let token = try oauth.flatMap(ClaudeOAuthToken.init)
        switch (token, token?.loginEnds) {
        case (nil, _) where oauth != nil: return .signedOut(.ended)
        case (nil, _) where item?.keychainOverflow != nil: throw AccountError(.sealed(self.item(service)))
        case (nil, _): return .signedOut(.missing)
        case (.some, let end?) where end <= .now: return .signedOut(.expired(end))
        case (let token?, _):
            return try readAccount().map { account throws(AccountError) in
                .credential(ClaudeCredential(token: token, account: account, identity: try account.known.identity(plan: token.document.known.subscriptionType)))
            } ?? .unidentified(token)
        }
    }

    func write(_ credential: ClaudeCredential, over item: JSONDocument<ClaudeCredentialItem>?) async throws(AccountError) {
        try await writeOAuth(credential.token.document, over: item)
        try await writeAccount(credential.account)
    }

    // --- [ACCOUNT_FILE]

    func identity() throws(AccountError) -> AccountIdentity? { try readAccount()?.known.identity(plan: nil) }

    func readAccount() throws(AccountError) -> JSONDocument<ClaudeOAuthAccount>? { try Self.read(existingConfigFile)?.known.oauthAccount }

    func writeAccount(_ account: JSONDocument<ClaudeOAuthAccount>) async throws(AccountError) {
        let file = existingConfigFile
        try file.deletingLastPathComponent().createDirectory()
        try await Self.runLocked([Lockfile(file.appendingPathExtension("lock"))]) { () async throws(AccountError) in
            let fields = try Self.read(file)?.fields ?? [:]
            let mode = try AccountError.catching(as: { (code: Errno) in .file(FileError(.system(code, at: file.filePath))) }) { () throws(Errno) in
                try file.ifPresent { () throws(Errno) in try file.filePath.stat().permissions }
            }
            let document = try AccountError.catching { try JSONEncoder().encode(JSONDocument(fields: fields, known: ClaudeAccountFile(oauthAccount: account, hasCompletedOnboarding: true))) }
            try await document.write(to: file, permissions: mode ?? .ownerReadWrite)
        }
    }

    private var existingConfigFile: URL {
        switch Result(catching: { () throws(Errno) in try directoryConfigFile.filePath.stat() }) {
        case .success(let stat) where stat.type == .regular:
            let writable = !stat.permissions.isDisjoint(with: [.ownerWrite, .groupWrite, .otherWrite])
            return stat.size > 0 || (writable && !FileManager.default.fileExists(atPath: configFile.path(percentEncoded: false))) ? directoryConfigFile : configFile
        default: return configFile
        }
    }

    private static func read(_ file: URL) throws(AccountError) -> JSONDocument<ClaudeAccountFile>? {
        try file.contents().map { data throws(AccountError) in try AccountError.catching { try JSONDecoder().decode(JSONDocument<ClaudeAccountFile>.self, from: data) } }
    }

    // --- [KEYCHAIN_ITEM]

    private static let itemSuffixes: [String] = ["", "-overflow-a", "-overflow-b"]

    private func item(_ service: String) -> KeychainItem { KeychainItem(service: service, account: username) }

    func readItem() async throws(AccountError) -> JSONDocument<ClaudeCredentialItem>? {
        let password: Data? =
            switch try await item(service).read() {
            case let held?: held
            case nil: try credentialFile.contents()
            }
        return try password.map { data throws(AccountError) in try AccountError.catching { try JSONDecoder().decode(JSONDocument<ClaudeCredentialItem>.self, from: data) } }
    }

    func writeOAuth(_ oauth: JSONDocument<ClaudeOAuthToken.Attributes>, over item: JSONDocument<ClaudeCredentialItem>?) async throws(AccountError) {
        let known = ClaudeCredentialItem(claudeAiOauth: oauth, keychainOverflow: nil)
        let document = JSONDocument(fields: item?.fields ?? [:], known: known)
        try await self.item(service).write(AccountError.catching { try JSONEncoder().encode(document) })
        try credentialFile.remove()
    }

    func deleteItem() async throws(AccountError) {
        try await AccountError.catching { try await withTaskCancellationShield { _ = try await Self.itemSuffixes.concurrentMap { suffix in try await item(service + suffix).delete() } } }
        try credentialFile.remove()
    }

    func moveItems(to destination: Self) async throws(AccountError) -> Bool {
        try await AccountError.catching {
            let moves = try await Array(Self.itemSuffixes.async.compactMap { suffix in try await moveItem(suffix: suffix, to: destination) })
            try Task.checkCancellation()
            try await moves.async.forEach { try await $0.source.delete() }
            return moves.contains(where: \.copied)
        }
    }

    private func moveItem(suffix: String, to destination: Self) async throws(AccountError) -> (source: KeychainItem, copied: Bool)? {
        let source = item(service + suffix)
        let target = destination.item(destination.service + suffix)
        switch try await source.read() {
        case nil: return nil
        case _ where source.service == target.service: return nil
        case let held?:
            switch try await target.read() {
            case let stored? where stored == held: return (source, false)
            case .some: throw AccountError(.keychainItemConflict(target))
            case nil: try await target.write(held)
            }
            switch try await target.read() {
            case let stored? where stored == held: return (source, true)
            default: throw AccountError(.keychainItemMissing(target))
            }
        }
    }

    // --- [LOCKS]

    static func storageWriteLockfile(in directory: URL) -> URL { directory.appending(path: ".storage-write.lock") }

    static func withLock<Value: Sendable>(directories: [URL], _ body: @escaping @Sendable () async throws(AccountError) -> Value) async throws(AccountError) -> Value {
        let lockfiles = try Set(directories).sorted { first, second in first.path(percentEncoded: false) < second.path(percentEncoded: false) }.map { directory throws(AccountError) in
            try directory.createDirectory()
            let canonical = try AccountError.catching(as: { (code: Errno) in .file(FileError(.system(code, at: directory.filePath))) }) { () throws(Errno) in try directory.canonical() }
            return [directory.appending(path: ".oauth_refresh.lock"), canonical.appendingPathExtension("lock")].map { url in Lockfile(url, policy: .init(stale: .seconds(60), update: .seconds(5))) }
                + [Lockfile(storageWriteLockfile(in: directory), policy: .init(stale: .seconds(15)))]
        }
        return try await runLocked(lockfiles.flatMap(\.self), body)
    }

    private static func runLocked<Value: Sendable>(_ lockfiles: [Lockfile], _ body: @escaping @Sendable () async throws(AccountError) -> Value) async throws(AccountError) -> Value {
        let (outcome, released): (Result<Value, AccountError>, AggregateError<FileError>?)
        do throws(AggregateError<FileError>) { (outcome, released) = try await Lockfile.withLocks(lockfiles, within: .seconds(10), body) } catch { throw .init(lockErrors: error) }
        return switch (outcome, released) {
        case (.success(let value), .none): value
        case (.success, .some(let errors)): throw .init(lockErrors: errors)
        case (.failure(let error), .none): throw error
        case (.failure(let error), .some(let errors)): throw error.releasing(.failure(AccountError(lockErrors: errors)))
        }
    }
}
