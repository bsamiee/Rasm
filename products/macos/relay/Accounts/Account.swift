internal import Applications
internal import CasePaths
internal import CasePathsCore
internal import Encoding
internal import Files
internal import Foundation
internal import Hosting
internal import JSONRPC
internal import Logging
internal import Processes
internal import Security
internal import Subprocess
internal import System

// --- [TYPES] ---------------------------------------------------------------------------

nonisolated enum Provider: String, CaseIterable, Codable, ErrorFactFormattable, Sendable {
    case claude
    case openAI
    case antigravity

    private var traits: (name: String, tool: String, desktop: String?) {
        switch self {
        case .claude: ("Claude", "Claude Code", nil)
        case .openAI: ("OpenAI", "Codex", "com.openai.codex")
        case .antigravity: ("Antigravity", "Antigravity CLI", "com.google.antigravity")
        }
    }

    var name: String { traits.name }
    var tool: String { traits.tool }
    var desktopBundleIdentifier: String? { traits.desktop }

    func formattedFact() -> String? { name }

    func metadata(_ id: UUID, _ fields: Logger.Metadata = [:]) -> Logger.Metadata {
        fields.merging(["provider": "\(name, privacy: .public)", "account": "\(id, privacy: .public)"]) { stated, _ in stated }
    }
}

@CasePathable nonisolated enum SignInCause: Codable, Equatable, Sendable {
    case missing
    case ended
    case expired(Date)
    case otherAccount
}

@CasePathable enum AccountOperation: Equatable, Sendable {
    case refresh
    case activate
    case signIn
    case remove

    var name: StaticString {
        switch self {
        case .refresh: "Refreshing usage"
        case .activate: "Switching account"
        case .signIn: "Signing in"
        case .remove: "Removing account"
        }
    }

    var level: Logger.Level {
        switch self {
        case .refresh: .debug
        case .activate, .signIn, .remove: .notice
        }
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

nonisolated enum LoginStore: Sendable { case active, saved }

nonisolated protocol ProviderClient: Sendable {
    func activeIdentity(active account: Account?) async throws(AccountError) -> AccountIdentity?
    func activate(_ account: Account, outgoing: Account?) async throws(AccountError) -> AccountIdentity
    func relaunchApplications(using account: Account) async throws(AccountError) -> [RunningApplication]
    func signIn(id: UUID, as expected: AccountIdentity?) async throws(AccountError) -> AccountIdentity
    func renew(_ account: Account, in store: LoginStore, from id: UUID) async throws(AccountError)
    func signOut(_ account: Account, in store: LoginStore) async throws(AccountError)
    func deletePrivateStore(id: UUID) async throws(AccountError)
    func usage(of account: Account, in store: LoginStore) async throws(AccountError) -> @Sendable () async throws(AccountError) -> (AccountIdentity, AccountUsage)
}

nonisolated extension Provider {
    func relaunchDesktop(within limit: Duration = .seconds(10), whileClosed work: () async throws(AccountError) -> Void = {}) async throws(AccountError) -> [RunningApplication] {
        switch desktopBundleIdentifier {
        case nil:
            try await work()
            return []
        case let identifier?:
            let closed = await Result { () async throws(ApplicationError) -> (value: Result<Void, AccountError>, reopened: [RunningApplication]) in
                try await RunningApplication.relaunching(bundleIdentifier: identifier, within: limit) { await Result { () async throws(AccountError) in try await work() } }
            }
            let (outcome, reopened) = try closed.mapError { (error: ApplicationError) -> AccountError in AccountError(error.reason == .refused ? .desktopRunning(self) : .application(error)) }.get()
            try outcome.get()
            return reopened
        }
    }
}

// --- [MODELS] --------------------------------------------------------------------------

nonisolated struct AccountIdentity: Codable, Equatable, Sendable {
    enum CodingKeys: String, CodingKey { case accountID, organizationID, email, plan, workspaceName }

    let accountID: String
    let organizationID: String?
    let email: String?
    let plan: String?
    let workspaceName: String?

    init(accountID: String?, organizationID: String?, email: String?, plan: String?, workspaceName: String? = nil) throws(AccountError) {
        switch (Self.nonempty(accountID), organizationID.map(Self.nonempty)) {
        case (let account?, .none): (self.accountID, self.organizationID) = (account, nil)
        case (let account?, .some(let organization?)): (self.accountID, self.organizationID) = (account, organization)
        case (let account, let organization):
            throw AccountError(.identityIncomplete([account == nil ? CodingKeys.accountID : nil, organization == .some(nil) ? CodingKeys.organizationID : nil].compactMap(\.self)))
        }
        (self.email, self.plan, self.workspaceName) = (Self.nonempty(email), Self.nonempty(plan), Self.nonempty(workspaceName))
    }

    init(from decoder: any Decoder) throws(DecodingError) {
        self = try DecodingError.converting(at: decoder.codingPath) {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            return try Self(
                accountID: fields.decode(String.self, forKey: .accountID), organizationID: fields.decodeIfPresent(String.self, forKey: .organizationID),
                email: fields.decodeIfPresent(String.self, forKey: .email), plan: fields.decodeIfPresent(String.self, forKey: .plan),
                workspaceName: fields.decodeIfPresent(String.self, forKey: .workspaceName))
        }
    }

    private init(identity: Self, email: String?, plan: String?, workspaceName: String?) {
        (accountID, organizationID) = (identity.accountID, identity.organizationID)
        (self.email, self.plan, self.workspaceName) = (Self.nonempty(email) ?? identity.email, Self.nonempty(plan) ?? identity.plan, Self.nonempty(workspaceName) ?? identity.workspaceName)
    }

    func enrich(email: String?, plan: String?, workspaceName: String?) -> Self { Self(identity: self, email: email, plan: plan, workspaceName: workspaceName) }

    func isSameAccount(as other: Self) -> Bool { accountID == other.accountID && organizationID == other.organizationID }

    private static func nonempty(_ value: String?) -> String? { value.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.flatMap { $0.isEmpty ? nil : $0 } }
}

nonisolated struct Account: Codable, Identifiable, Sendable {
    private enum CodingKeys: CodingKey { case id, provider }

    let id: UUID
    let provider: Provider
    let identity: AccountIdentity

    init(id: UUID, provider: Provider, identity: AccountIdentity) { (self.id, self.provider, self.identity) = (id, provider, identity) }

    init(from decoder: any Decoder) throws(DecodingError) {
        self = try DecodingError.converting(at: decoder.codingPath) {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            return try Self(id: fields.decode(UUID.self, forKey: .id), provider: fields.decode(Provider.self, forKey: .provider), identity: AccountIdentity(from: decoder))
        }
    }

    func encode(to encoder: any Encoder) throws(EncodingError) {
        try EncodingError.converting(self, at: encoder.codingPath) {
            var fields = encoder.container(keyedBy: CodingKeys.self)
            try fields.encode(id, forKey: .id)
            try fields.encode(provider, forKey: .provider)
            try identity.encode(to: encoder)
        }
    }

    var personLabel: String { identity.email ?? "Account \(id.uuidString.suffix(8))" }

    var workspaceLabel: String? { provider == .openAI ? identity.workspaceName ?? workspaceReference : nil }

    var displayName: String { [personLabel, workspaceLabel].compactMap(\.self).joined(separator: readingSeparator) }

    private var workspaceReference: String? { identity.organizationID.map { "Workspace \($0.suffix(8))" } }

    var identifyingName: String { [displayName, identity.workspaceName == nil ? nil : workspaceReference].compactMap(\.self).joined(separator: readingSeparator) }

    func metadata(_ fields: Logger.Metadata = [:]) -> Logger.Metadata {
        provider.metadata(id, fields.merging(identity.email.map { email in ["email": "\(email, privacy: .private)"] } ?? [:]) { stated, _ in stated })
    }
}

@CasePathable enum AuthenticationRefusal: Sendable {
    case differentAccount(expected: String, signedInAs: String? = nil)
    case failure(AccountError)
}

@CasePathable enum AuthenticationPhase: Sendable {
    case pending
    case refused(AuthenticationRefusal)
    case connected
    case cancelling
}

struct AuthenticationPresentation: Sendable {
    let id: UUID
    let provider: Provider
    var phase: AuthenticationPhase
}

// --- [ERRORS] --------------------------------------------------------------------------

@ErrorStorage nonisolated struct AccountError: ClassifyingError {
    @CasePathable @ErrorReason enum Reason {
        case identityIncomplete([AccountIdentity.CodingKeys])
        case identityUnconfirmed
        case idTokenMalformed
        case accessTokenMissing
        case accountEntryMissing
        case outOfRange(RateLimitKind, percent: Double)
        indirect case invalid(AggregateError<AccountError>)
        case usageUnavailable(Provider)
        case weeklyUsageMissing
        case usageWorkspaceMismatch(reported: String)
        case decoding(DecodingError)
        case encoding(EncodingError)
        case file(FileError)
        case keychain(OSStatus)
        case keychainItemMissing(KeychainItem)
        case keychainItemConflict(KeychainItem)
        case keychainItemUnreadable(KeychainItem)
        case sealed(KeychainItem)
        case process(ProcessError)
        case rpc(JSONRPCError)
        case foundation(NSError)
        case notInstalled(Provider)
        case timedOut(Provider, Duration)
        case cancelled
        case signInRequired(Provider, SignInCause)
        case signInPageInvalid(URL)
        case signInPageUnopened(URL)
        case signInRefused(reason: String?)
        case accountOnHold(appeal: URL)
        case activeAccountChanged(Provider)
        case unmanagedActiveLogin
        case keyringStorage
        case forcedWorkspace(JSONValue)
        case desktopRunning(Provider)
        case application(ApplicationError)
        indirect case cleanup(operation: AccountError, release: AccountError)

        var recoverySuggestion: String? {
            switch self {
            case .file(let failure) where failure.reason.is(\.alreadyLocked): "Retry when the credential update finishes"
            case .keychain(let status): SecCopyErrorMessageString(status, nil) as String?
            case .notInstalled(let provider): "Install \(provider.tool) to use \(provider.name) accounts"
            case .signInPageUnopened(let page): "Open \(page.absoluteString) in a browser"
            case .accountOnHold(let appeal): "View details or appeal at \(appeal.absoluteString)"
            case .unmanagedActiveLogin: "Switch Codex to ChatGPT sign-in first"
            case .keyringStorage: "Set cli_auth_credentials_store = \"file\" to switch accounts"
            case .forcedWorkspace: "Unset forced_chatgpt_workspace_id to switch accounts"
            case .desktopRunning(let provider): "Quit and reopen the \(provider.tool) app to use this account there"
            case .cleanup(let operation, _): operation.recoverySuggestion
            default: nil
            }
        }
    }

    static func reason(classifying error: any Error) -> Reason {
        switch error {
        case let failure as Self: failure.reason
        case is CancellationError: .cancelled
        case let failure as DecodingError: .decoding(failure)
        case let failure as EncodingError: .encoding(failure)
        case let failure as ApplicationError: .application(failure)
        case let failure as FileError where failure.reason.is(\.cancelled): .cancelled
        case let failure as FileError: .file(failure)
        case let failure as ProcessError where failure.reason.is(\.cancelled): .cancelled
        case let failure as ProcessError: .process(failure)
        case let failure as JSONRPCError where failure.reason.is(\.cancelled): .cancelled
        case let failure as JSONRPCError: .rpc(failure)
        case let failure as SubprocessError: .process(ProcessError(.subprocess(failure)))
        case is Errno, is POSIXError, is CocoaError: .file(FileError(FileError.reason(classifying: error)))
        default: .foundation(error as NSError)
        }
    }
}

nonisolated extension AccountError {
    init(_ provider: Provider, child failure: ProcessError) {
        let reason: Reason =
            switch failure.reason {
            case .cancelled: .cancelled
            case .subprocess(let error) where error.code == .executableNotFound: .notInstalled(provider)
            case .exit(_, _, let standardError) where standardError.contains("Your account is on hold"):
                standardError.firstMatch(of: URL.ParseStrategy()).map { link in .accountOnHold(appeal: link.output) } ?? .process(failure)
            default: .process(failure)
            }
        self.init(reason)
    }

    init(lockErrors causes: AggregateError<FileError>) { self.init(.file(causes.remaining.isEmpty ? causes.first : FileError(.aggregate(causes)))) }

    func releasing(_ release: Result<Void, Self>) -> Self {
        switch release {
        case .success: self
        case .failure(let error): Self(.cleanup(operation: self, release: error))
        }
    }

    var cause: Self { reason[case: \.cleanup]?.operation.cause ?? self }

    var signIn: SignInCause? { cause.reason[case: \.signInRequired]?.1 }

    var isCancellation: Bool { cause.reason.is(\.cancelled) }
}
