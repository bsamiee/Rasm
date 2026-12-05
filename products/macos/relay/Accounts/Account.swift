import CasePaths
import Encoding
import Files
import Foundation
import Logging
import Processes
import RPC
import Security
import Subprocess
import Telemetry

// --- [TYPES] ---------------------------------------------------------------------------

nonisolated enum Provider: String, CaseIterable, Codable, Sendable {
    case claude
    case openAI
    case antigravity

    var name: String {
        switch self {
            case .claude: "Claude"
            case .openAI: "OpenAI"
            case .antigravity: "Antigravity"
        }
    }

    var tool: String {
        switch self {
            case .claude: "Claude Code"
            case .openAI: "Codex"
            case .antigravity: "Antigravity CLI"
        }
    }

    func metadata(_ id: UUID, _ fields: Logger.Metadata = [:]) -> Logger.Metadata {
        fields.merging(["provider": "\(name, privacy: .public)", "account": "\(id, privacy: .public)"]) { stated, _ in stated }
    }
}

nonisolated enum SignInCause: Codable, Equatable, Sendable {
    case missing
    case ended
    case expired(Date)
    case otherAccount
}

enum AccountOperation: Sendable {
    case refresh
    case activate
    case signIn
    case signOut
    case remove

    var name: StaticString {
        switch self {
            case .refresh: "Refreshing usage"
            case .activate: "Switching account"
            case .signIn: "Signing in"
            case .signOut: "Signing out"
            case .remove: "Removing account"
        }
    }

    var level: Logger.Level {
        switch self {
            case .refresh: .debug
            case .activate, .signIn, .signOut, .remove: .notice
        }
    }
}

nonisolated protocol ProviderClient: Actor {
    func activeIdentity(active: Account?) async throws(AccountFailure) -> AccountIdentity?
    func activate(_ account: Account, outgoing: Account?) async throws(AccountFailure) -> AccountIdentity
    func signIn(_ target: SignInTarget, codes: AsyncStream<String>) async throws(AccountFailure) -> AccountIdentity
    func signOut(_ account: Account, isActive: Bool) async throws(AccountFailure)
    func deletePrivateStore(id: UUID) async throws(AccountFailure)
    func usage(for account: Account, isActive: Bool) async throws(AccountFailure) -> AccountUsage
}

// --- [MODELS] --------------------------------------------------------------------------

nonisolated struct AccountIdentity: Codable, Equatable, Sendable {
    let accountID: String
    let organizationID: String?
    let email: String
    let plan: String?

    init(accountID: String?, organizationID: String?, email: String?, plan: String?) throws(AccountFailure) {
        func require(_ value: String?, _ field: CodingKeys) -> Result<String, AggregateError<AccountFailure>> {
            value.map { value in value.trimmingCharacters(in: .whitespacesAndNewlines) }.flatMap { value in value.isEmpty ? nil : value }.map(Result.success)
                ?? .failure(AggregateError(first: AccountFailure(subject: field.stringValue, reason: .missing)))
        }
        (self.accountID, self.email, self.organizationID) = try AggregateError.combine(
            require(accountID, .accountID),
            require(email, .email),
            organizationID.map { value in require(value, .organizationID).map(Optional.some) } ?? .success(nil),
        )
        .mapError { causes in AccountFailure(subject: "Account identity", reason: .invalid(causes)) }
        .get()
        self.plan = plan
    }

    init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            accountID: fields.decode(String.self, forKey: .accountID),
            organizationID: fields.decodeIfPresent(String.self, forKey: .organizationID),
            email: fields.decode(String.self, forKey: .email),
            plan: fields.decodeIfPresent(String.self, forKey: .plan),
        )
    }

    func isSameAccount(as other: Self) -> Bool {
        accountID == other.accountID && organizationID == other.organizationID
    }
}

nonisolated struct Account: Codable, Identifiable, Sendable {
    private enum CodingKeys: CodingKey {
        case id, provider
    }

    let id: UUID
    let provider: Provider
    var identity: AccountIdentity

    init(id: UUID, provider: Provider, identity: AccountIdentity) {
        (self.id, self.provider, self.identity) = (id, provider, identity)
    }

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

    func metadata(_ fields: Logger.Metadata = [:]) -> Logger.Metadata {
        provider.metadata(id, fields.merging(["email": "\(identity.email, privacy: .private)"]) { stated, _ in stated })
    }
}

nonisolated enum SignInTarget: Sendable {
    case newAccount(UUID)
    case account(Account, isActive: Bool)
}

enum AuthenticationRefusal: Sendable {
    case differentAccount(email: String, signedInAs: String? = nil)
    case alreadyConnected(email: String)
    case failure(AccountFailure)
}

@CasePathable
enum AuthenticationPhase: Sendable {
    case pending
    case completing
    case refused(AuthenticationRefusal)
    case cancelling
}

struct AuthenticationPresentation: Identifiable, Sendable {
    let id: UUID
    let provider: Provider
    var phase: AuthenticationPhase
    let startedAt: Date
    let codes: AsyncStream<String>.Continuation
}

// --- [ERRORS] --------------------------------------------------------------------------

nonisolated struct AccountFailure: LocalizedError, CustomNSError, LockFailure {
    @CasePathable
    enum Reason: Sendable {
        case missing
        case outOfRange
        indirect case invalid(AggregateError<AccountFailure>)
        case unreadable(any Error)
        case filesystem(any Error)
        case notInstalled
        case process(ProcessFailure)
        case rpc(RPCFailure)
        case lock(FileFailure)
        case timedOut(Duration)
        case cancelled
        case interactionNotAllowed
        case signInRequired(SignInCause)
        case sealed
        case signInPageUnopened
        case signInRefused(reason: String?)
        case accountOnHold(appeal: URL)
        case activeAccountChanged
        case antigravitySettings(AntigravitySettingsFailure)
        case usageUnavailable
        case keyringStorage
        case forcedWorkspace
        case desktopRunning
        indirect case cleanup(operation: AccountFailure, release: AccountFailure)
    }

    let subject: String
    let reason: Reason

    init(subject: String, reason: Reason) {
        (self.subject, self.reason) = (subject, reason)
    }

    init(_ provider: Provider, _ reason: Reason) {
        self.init(subject: provider.name, reason: reason)
    }

    init(_ provider: Provider, child failure: ProcessFailure) {
        let reason: Reason =
            switch failure.reason {
                case .cancelled: .cancelled
                case .subprocess(let error) where error.code == .executableNotFound: .notInstalled
                case .exit(_, let standardError) where standardError.contains("Your account is on hold"):
                    standardError.firstMatch(of: URL.ParseStrategy()).map { link in .accountOnHold(appeal: link.output) } ?? .process(failure)
                default: .process(failure)
            }
        self.init(subject: provider.tool, reason: reason)
    }

    static func lock(_ failure: FileFailure) -> Self { Self(subject: failure.subject, reason: .lock(failure)) }

    static var cancelled: Self { Self(subject: "Lock", reason: .cancelled) }

    func releasing(_ release: Result<Void, Self>) -> Self {
        switch release {
            case .success: self
            case .failure(let error): Self(subject: subject, reason: .cleanup(operation: self, release: error))
        }
    }

    var cause: Self { reason[case: \.cleanup]?.operation.cause ?? self }

    var signIn: SignInCause? { cause.reason[case: \.signInRequired] }

    var isCancellation: Bool { cause.reason.is(\.cancelled) }

    var errorDescription: String? {
        switch reason {
            case .missing: "\(subject) missing"
            case .outOfRange: "\(subject) out of range"
            case .invalid(let causes): "\(subject) invalid: \(causes.errors.map(\.localizedDescription).joined(separator: ", "))"
            case .unreadable: "Unreadable \(subject)"
            case .filesystem(let error): "\(subject) access failed: \(error.localizedDescription)"
            case .notInstalled: "\(subject) not installed"
            case .process(let failure): failure.localizedDescription
            case .rpc(let failure): "\(subject) failed: \(failure.localizedDescription)"
            case .lock(let failure) where failure.reason.is(\.alreadyLocked): "Credential update in progress, retry after it finishes"
            case .lock(let failure): failure.localizedDescription
            case .timedOut(let timeout): "\(subject) timed out after \(timeout.formatted(.units(width: .wide)))"
            case .cancelled: "\(subject) canceled"
            case .interactionNotAllowed: SecCopyErrorMessageString(errSecInteractionNotAllowed, nil) as String?
            case .signInRequired(.missing): "\(subject) holds no login"
            case .signInRequired(.ended): "\(subject) login ended"
            case .signInRequired(.expired(let end)): "\(subject) login expired \(end.formatted(.iso8601))"
            case .signInRequired(.otherAccount): "\(subject) holds another account"
            case .sealed: "\(subject) login sealed in overflow Keychain items"
            case .signInPageUnopened: "Could not open \(subject) sign-in page"
            case .signInRefused(let detail): ["\(subject) sign-in failed", detail].compactMap(\.self).joined(separator: ". ")
            case .accountOnHold(let appeal): "\(subject) account on hold, view details or appeal at \(appeal.absoluteString)"
            case .activeAccountChanged: "Active \(subject) account changed"
            case .antigravitySettings(let error): error.localizedDescription
            case .usageUnavailable: "\(subject) could not fetch usage"
            case .keyringStorage: "Set cli_auth_credentials_store = \"file\" to switch accounts"
            case .forcedWorkspace: "Unset forced_chatgpt_workspace_id to switch accounts"
            case .desktopRunning: "Quit \(subject) to switch accounts"
            case .cleanup(let operation, _): operation.localizedDescription
        }
    }

    var errorUserInfo: [String: Any] {
        switch reason {
            case .unreadable(let cause), .filesystem(let cause), .process(let cause as any Error), .rpc(let cause as any Error), .lock(let cause as any Error):
                [NSUnderlyingErrorKey: cause]
            case .invalid(let causes): [NSMultipleUnderlyingErrorsKey: causes.errors]
            case .antigravitySettings(let error): [NSUnderlyingErrorKey: error]
            case .cleanup(let operation, let release): [NSUnderlyingErrorKey: operation, NSMultipleUnderlyingErrorsKey: [release]]
            case .missing, .outOfRange, .notInstalled, .timedOut, .cancelled, .interactionNotAllowed, .signInRequired, .sealed, .signInPageUnopened, .signInRefused, .accountOnHold,
                .activeAccountChanged, .usageUnavailable, .keyringStorage, .forcedWorkspace, .desktopRunning:
                [:]
        }
    }
}
