internal import CasePaths
internal import CasePathsCore
internal import Encoding
internal import Files
internal import Foundation
internal import Logging
internal import Processes
internal import RPC
internal import Security
internal import Subprocess
internal import Hosting

// --- [TYPES] ---------------------------------------------------------------------------

nonisolated enum Provider: String, CaseIterable, Codable, Sendable {
    case claude
    case openAI
    case antigravity

    private var traits: (name: String, tool: String) {
        switch self {
        case .claude: ("Claude", "Claude Code")
        case .openAI: ("OpenAI", "Codex")
        case .antigravity: ("Antigravity", "Antigravity CLI")
        }
    }

    var name: String { traits.name }
    var tool: String { traits.tool }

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

// --- [MODELS] --------------------------------------------------------------------------

nonisolated struct ProviderDriver: Sendable {
    enum Login: Sendable {
        case identity(AccountIdentity)
        case antigravity(AntigravityLogin)
    }

    enum UsageRead: Sendable {
        case reading(AccountUsage)
        case request(@Sendable () async throws(AccountError) -> (AccountIdentity, AccountUsage))
    }

    enum UsageSource: Sendable {
        case polling(@Sendable (Account, Bool) async throws(AccountError) -> UsageRead)
        case statusLine
    }

    let activeIdentity: @Sendable (Account?) async throws(AccountError) -> AccountIdentity?
    let activate: @Sendable (Account, Account?, @MainActor @Sendable (AccountIdentity) async -> UUID) async throws(AccountError) -> AccountIdentity
    let signOut: @Sendable (Account, Bool) async throws(AccountError) -> Void
    let deletePrivateStore: @Sendable (UUID) async throws(AccountError) -> Void
    let usage: UsageSource
}

nonisolated struct AccountIdentity: Codable, Equatable, Sendable {
    let accountID: String
    let organizationID: String?
    let email: String?
    let plan: String?
    let workspaceName: String?

    init(accountID: String?, organizationID: String?, email: String?, plan: String?, workspaceName: String? = nil) throws(AccountError) {
        func require(_ value: String?, _ field: CodingKeys) -> Result<String, AggregateError<AccountError>> {
            Self.nonempty(value).map(Result.success) ?? .failure(AggregateError(first: AccountError(subject: field.stringValue, reason: .missing)))
        }
        do throws(AggregateError<AccountError>) {
            (self.accountID, self.organizationID) = try AggregateError.combine(
                require(accountID, .accountID), organizationID.map { value in require(value, .organizationID).map(Optional.some) } ?? .success(nil)
            ).get()
        } catch { throw .init(subject: "Account identity", reason: .invalid(error)) }
        (self.email, self.plan, self.workspaceName) = (Self.nonempty(email), Self.nonempty(plan), Self.nonempty(workspaceName))
    }

    init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            accountID: fields.decode(String.self, forKey: .accountID), organizationID: fields.decodeIfPresent(String.self, forKey: .organizationID),
            email: fields.decodeIfPresent(String.self, forKey: .email), plan: fields.decodeIfPresent(String.self, forKey: .plan),
            workspaceName: fields.decodeIfPresent(String.self, forKey: .workspaceName))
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

    init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(id: fields.decode(UUID.self, forKey: .id), provider: fields.decode(Provider.self, forKey: .provider), identity: AccountIdentity(from: decoder))
    }

    func encode(to encoder: any Encoder) throws {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encode(id, forKey: .id)
        try fields.encode(provider, forKey: .provider)
        try identity.encode(to: encoder)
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

@CasePathable nonisolated enum SignInTarget: Sendable {
    case newAccount(UUID)
    case account(Account, isActive: Bool)
}

@CasePathable enum AuthenticationRefusal: Sendable {
    case differentAccount(expected: String, signedInAs: String? = nil)
    case alreadyConnected(account: String)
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
        case missing
        case outOfRange

        indirect case invalid(AggregateError<AccountError>)
        case unreadable(NSError)
        case filesystem(NSError)
        case notInstalled
        case process(ProcessError)
        case rpc(RPCError)
        case lock(cause: FileError)
        case timedOut(Duration)
        case cancelled
        case interactionNotAllowed
        case signInRequired(SignInCause)
        case sealed
        case signInPageUnopened
        case signInRefused(reason: String?)
        case accountOnHold(appeal: URL)
        case activeAccountChanged
        case unmanagedActiveLogin
        case identityUnconfirmed
        case antigravitySettingsDisabled
        case antigravitySettingsChanged(URL?)
        case antigravityHelperMissing
        case antigravityInvalidDocument
        case antigravityInvalidStatusLine
        case usageUnavailable
        case usageWorkspaceMismatch
        case keyringStorage
        case forcedWorkspace
        case desktopRunning
        indirect case cleanup(operation: AccountError, release: AccountError)

        func errorDescription(for subject: String) -> String? {
            switch self {
            case .missing: "\(subject) missing"
            case .outOfRange: "\(subject) out of range"
            case .invalid(let causes): "\(subject) invalid: \(causes.errors.map(\.localizedDescription).joined(separator: ", "))"
            case .unreadable: "\(subject) unreadable"
            case .filesystem(let error): "\(subject) access failed: \(error.localizedDescription)"
            case .notInstalled: "\(subject) not installed"
            case .process(let failure): failure.localizedDescription
            case .rpc(let failure): "\(subject) failed: \(failure.localizedDescription)"
            case .lock(let failure) where failure.reason.is(\.alreadyLocked): "Credential update in progress, retry when finished"
            case .lock(let failure): failure.localizedDescription
            case .timedOut(let timeout): "\(subject) timed out after \(timeout.formatted(.units(width: .wide)))"
            case .cancelled: "\(subject) canceled"
            case .interactionNotAllowed: SecCopyErrorMessageString(errSecInteractionNotAllowed, nil) as String?
            case .signInRequired(.missing): "\(subject) sign-in missing"
            case .signInRequired(.ended): "\(subject) sign-in ended"
            case .signInRequired(.expired(let end)): "\(subject) sign-in expired \(end.formatted(.iso8601))"
            case .signInRequired(.otherAccount): "\(subject) holds another account"
            case .sealed: "\(subject) sign-in sealed in overflow Keychain items"
            case .signInPageUnopened: "Could not open \(subject) sign-in page"
            case .signInRefused(let detail): ["\(subject) sign-in failed", detail].compactMap(\.self).joined(separator: ". ")
            case .accountOnHold(let appeal): "\(subject) account on hold. View details or appeal at \(appeal.absoluteString)"
            case .activeAccountChanged: "Active \(subject) account changed"
            case .unmanagedActiveLogin: "Codex is using a different sign-in method. Switch to ChatGPT in Codex first."
            case .identityUnconfirmed: "Could not confirm the \(subject) account and workspace"
            case .antigravitySettingsDisabled: "Antigravity CLI status line is disabled in its settings"
            case .antigravitySettingsChanged(nil): "Antigravity CLI settings changed during setup, try again"
            case .antigravitySettingsChanged(let backup?): "Antigravity CLI settings changed during setup, displaced settings saved at \(backup.path(percentEncoded: false))"
            case .antigravityHelperMissing: "Relay’s Antigravity capture helper is missing"
            case .antigravityInvalidDocument: "Antigravity CLI settings must be a JSON object"
            case .antigravityInvalidStatusLine: "Antigravity CLI status line settings are unreadable"
            case .usageUnavailable: "\(subject) could not fetch usage"
            case .usageWorkspaceMismatch: "\(subject) returned usage for another workspace"
            case .keyringStorage: "Set cli_auth_credentials_store = \"file\" to switch accounts"
            case .forcedWorkspace: "Unset forced_chatgpt_workspace_id to switch accounts"
            case .desktopRunning: "Quit \(subject) to switch accounts"
            case .cleanup(let operation, _): operation.localizedDescription
            }
        }
    }

    init(subject: String, classifying error: any Error) {
        self.subject = subject
        self.reason =
            switch error {
            case is DecodingError, is EncodingError: .unreadable(.preservingCodingContext(error))
            case is CancellationError: .cancelled
            case let value as ProcessError: .process(value)
            case let value as RPCError: .rpc(value)
            default: .filesystem(error as NSError)
            }
    }
}

nonisolated extension AccountError {
    init(_ provider: Provider, _ reason: AccountError.Reason) { self.init(subject: provider.name, reason: reason) }

    init(_ provider: Provider, child failure: ProcessError) {
        let reason: AccountError.Reason =
            switch failure.reason {
            case .cancelled: .cancelled
            case .subprocess(let error) where error.code == .executableNotFound: .notInstalled
            case .exit(_, let standardError) where standardError.contains("Your account is on hold"):
                standardError.firstMatch(of: URL.ParseStrategy()).map { link in .accountOnHold(appeal: link.output) } ?? .process(failure)
            default: .process(failure)
            }
        self.init(subject: provider.tool, reason: reason)
    }

    init(lockErrors causes: AggregateError<FileError>) {
        let first = Self(subject: causes.first.subject, reason: .lock(cause: causes.first))
        let remaining = causes.errors.dropFirst().map { error in Self(subject: error.subject, reason: .lock(cause: error)) }
        let (subject, reason): (String, AccountError.Reason) = remaining.isEmpty ? (first.subject, first.reason) : ("Credential locks", .invalid(AggregateError(first: first, remaining: remaining)))
        self.init(subject: subject, reason: reason)
    }

    func releasing(_ release: Result<Void, Self>) -> Self {
        switch release {
        case .success: self
        case .failure(let error): Self(subject: subject, reason: .cleanup(operation: self, release: error))
        }
    }

    var cause: Self { reason[case: \.cleanup]?.operation.cause ?? self }

    var signIn: SignInCause? { cause.reason[case: \.signInRequired] }

    var isCancellation: Bool { cause.reason.is(\.cancelled) }
}
