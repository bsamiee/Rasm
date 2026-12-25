internal import Applications
internal import CasePaths
internal import CasePathsCore
internal import Concurrency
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

nonisolated enum Provider: String, CaseIterable, Codable, CustomStringConvertible, Sendable {
    case claude
    case openAI
    case antigravity
    case colab

    private var traits: (name: String, tool: String, desktop: String?) {
        switch self {
        case .claude: ("Claude", "Claude Code", nil)
        case .openAI: ("OpenAI", "Codex", "com.openai.codex")
        case .antigravity: ("Antigravity", "Antigravity CLI", "com.google.antigravity")
        case .colab: ("Colab", "Colab CLI", nil)
        }
    }

    var name: String { traits.name }
    var tool: String { traits.tool }
    var desktopBundleIdentifier: String? { traits.desktop }

    var description: String { name }

    func metadata(_ id: UUID, _ fields: Logger.Metadata = [:]) -> Logger.Metadata {
        fields.merging(["provider": "\(name, privacy: .public)", "account": "\(id, privacy: .public)"]) { stated, _ in stated }
    }
}

nonisolated struct AccountIdentity: Codable, Equatable, Sendable {
    enum CodingKeys: String, CodingKey { case accountID, organizationID, email, plan, workspaceName }

    let accountID: String
    let organizationID: String?
    private(set) var email: String?
    private(set) var plan: String?
    private(set) var workspaceName: String?

    init(accountID: String?, organizationID: String?, email: String?, plan: String?, workspaceName: String? = nil) throws(AccountError) {
        switch (accountID?.filled, organizationID.map(\.filled)) {
        case (let account?, nil): (self.accountID, self.organizationID) = (account, nil)
        case (let account?, let organization??): (self.accountID, self.organizationID) = (account, organization)
        case (let account, let organization): throw AccountError.identityIncomplete((account == nil ? [.accountID] : []) + (organization == .some(nil) ? [.organizationID] : []))
        }
        (self.email, self.plan, self.workspaceName) = (email?.filled, plan?.filled, workspaceName?.filled)
    }

    init(from decoder: any Decoder) throws(any Error) {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        self = try Self(
            accountID: fields.decode(String.self, forKey: .accountID), organizationID: fields.decodeIfPresent(String.self, forKey: .organizationID),
            email: fields.decodeIfPresent(String.self, forKey: .email), plan: fields.decodeIfPresent(String.self, forKey: .plan),
            workspaceName: fields.decodeIfPresent(String.self, forKey: .workspaceName))
    }

    func enriched(email: String?, plan: String?, workspaceName: String?) -> Self {
        var enriched = self
        (enriched.email, enriched.plan, enriched.workspaceName) = (email?.filled ?? self.email, plan?.filled ?? self.plan, workspaceName?.filled ?? self.workspaceName)
        return enriched
    }

    func enriched(by current: Self) -> Self? { isSameAccount(as: current) ? enriched(email: current.email, plan: current.plan, workspaceName: current.workspaceName) : nil }

    func isSameAccount(as other: Self) -> Bool { accountID == other.accountID && organizationID == other.organizationID }
}

nonisolated struct Account: Codable, Identifiable, Sendable {
    private enum CodingKeys: CodingKey { case id, provider }

    let id: UUID
    let provider: Provider
    var identity: AccountIdentity

    var personLabel: String { identity.email ?? "Account \(id.uuidString.suffix(8))" }

    private var workspaceLabel: String? { provider == .openAI ? identity.workspaceName ?? workspaceReference : nil }

    private var workspaceReference: String? { identity.organizationID.map { "Workspace \($0.suffix(8))" } }

    var identifyingName: String { [personLabel, workspaceLabel, identity.workspaceName == nil ? nil : workspaceReference].compactMap(\.self).joined(separator: readingSeparator) }

    func metadata(_ fields: Logger.Metadata = [:]) -> Logger.Metadata {
        provider.metadata(id, fields.merging(identity.email.map { email in ["email": "\(email, privacy: .private)"] } ?? [:]) { stated, _ in stated })
    }
}

nonisolated extension Account {
    init(from decoder: any Decoder) throws(any Error) {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        self = try Self(id: fields.decode(UUID.self, forKey: .id), provider: fields.decode(Provider.self, forKey: .provider), identity: AccountIdentity(from: decoder))
    }

    func encode(to encoder: any Encoder) throws(any Error) {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encode(id, forKey: .id)
        try fields.encode(provider, forKey: .provider)
        try identity.encode(to: encoder)
    }
}

enum AccountOperation: String, Sendable {
    case refresh = "Refreshing usage"
    case activate = "Switching account"
    case signIn = "Signing in"
    case remove = "Removing account"

    var traits: (level: Logger.Level, awaitsPrevious: Bool) {
        switch self {
        case .refresh: (.debug, true)
        case .activate, .signIn: (.notice, false)
        case .remove: (.notice, true)
        }
    }
}

@CasePathable nonisolated enum SignInCause: Codable, Equatable, Sendable {
    case missing
    case ended
    case expired(Date)
    case otherAccount
}

struct SignInAttempt: Sendable {
    @CasePathable enum Phase: Sendable {
        case pending
        case cancelling
        case connected
        case refused(AccountError)
    }

    let id: UUID
    let provider: Provider
    let task: Task<Void, Never>
    var phase = Phase.pending

    var isRunning: Bool { phase.is(\.pending) || phase.is(\.cancelling) }

    func ended(_ phase: Phase, id: UUID? = nil) -> Self { Self(id: id ?? self.id, provider: provider, task: task, phase: phase) }
}

@CasePathable @DomainError nonisolated enum AccountError: AggregateError, CancellableError, ClassifyingError {
    case identityIncomplete([AccountIdentity.CodingKeys])
    case identityUnconfirmed
    case idTokenMalformed
    case accessTokenMissing
    case accountEntryMissing
    case outOfRange(RateLimitKind, percent: Double)
    case usageUnavailable(Provider)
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
    case signedInToOtherAccount(String)
    case accountOnHold(appeal: URL)
    case activeAccountChanged(Provider)
    case unmanagedActiveLogin
    case keyringStorage
    case forcedWorkspace(JSONValue)
    case desktopRunning(Provider)
    case sessionsOnDaemon([CodexProcess])
    case loginRenewing([CodexProcess])
    case otherAccountActive(Provider, held: String?)
    case application(ApplicationError)
    case aggregate([Self])

    var recoverySuggestion: String? {
        switch self {
        case .file(let failure) where failure.is(\.alreadyLocked): "Retry when the credential update finishes"
        case .keychain(let status): SecCopyErrorMessageString(status, nil) as String?
        case .notInstalled(let provider): "Install \(provider.tool) to use \(provider.name) accounts"
        case .signInPageUnopened(let page): "Open \(page.absoluteString) in a browser"
        case .accountOnHold(let appeal): "View details or appeal at \(appeal.absoluteString)"
        case .unmanagedActiveLogin: "Switch Codex to ChatGPT sign-in first"
        case .keyringStorage: "Set cli_auth_credentials_store = \"file\" to switch accounts"
        case .forcedWorkspace: "Unset forced_chatgpt_workspace_id to switch accounts"
        case .desktopRunning(let provider): "Quit the \(provider.tool) app and try again"
        case .sessionsOnDaemon: "Switch again once these Codex sessions in a terminal end"
        case .loginRenewing: "Switch again once these Codex sessions renew the login or end"
        default: underlyingRecoverySuggestion
        }
    }

    init(classifying error: any Error) {
        self =
            switch error {
            case is CancellationError: .cancelled
            case let failure as DecodingError: .decoding(failure)
            case let failure as EncodingError: .encoding(failure)
            case let failure as ApplicationError: .application(failure)
            case let failure as FileError: Self(failure.errors.map { cause in cause.is(\.cancelled) ? .cancelled : .file(cause) }) ?? .file(failure)
            case let failure as ProcessError where failure.is(\.cancelled): .cancelled
            case let failure as ProcessError: .process(failure)
            case let failure as JSONRPCError where failure.is(\.cancelled): .cancelled
            case let failure as JSONRPCError: .rpc(failure)
            case let failure as SubprocessError: .process(.subprocess(failure))
            case is Errno, is POSIXError, is CocoaError: .file(FileError(error))
            default: .foundation(error as NSError)
            }
    }
}

nonisolated extension AccountError {
    init(_ provider: Provider, child failure: ProcessError) {
        self =
            switch failure {
            case .cancelled: .cancelled
            case .subprocess(let error) where error.code == .executableNotFound: .notInstalled(provider)
            case .exit(_, _, let standardError) where standardError.contains("Your account is on hold"):
                standardError.firstMatch(of: URL.ParseStrategy()).map { link in .accountOnHold(appeal: link.output) } ?? .process(failure)
            default: .process(failure)
            }
    }

    init(_ provider: Provider, connectedTo executable: Executable, _ failure: JSONRPCError) {
        self =
            switch failure {
            case .process(let error): Self(provider, child: ProcessError.subprocess(error))
            case .exited(let status, let standardError): Self(provider, child: ProcessError.exit(executable, status, standardError: standardError))
            default: Self(failure)
            }
    }

    var cause: Self { errors.first ?? self }

    var signIn: SignInCause? { cause[case: \.signInRequired]?.1 }

    var isCancellation: Bool { cause.is(\.cancelled) }

    var isInternalRefusal: Bool { cause[case: \.rpc]?[case: \.refused]?.code == JSONRPCError.ErrorObject.Code.internalError }

    var isTransient: Bool {
        switch cause {
        case .usageUnavailable, .timedOut: true
        case .process(let failure): failure.is(\.timedOut)
        case .rpc(let failure): failure.is(\.timedOut) || isInternalRefusal
        default: false
        }
    }
}

nonisolated extension String {
    var filled: String? {
        let text = trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }
}
