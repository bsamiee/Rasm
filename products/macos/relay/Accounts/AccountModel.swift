internal import Foundation
internal import Observation
internal import OrderedCollections

// --- [TYPES] ---------------------------------------------------------------------------

enum StorageState: Equatable, Sendable {
    case loading
    case available
    case unavailable(AccountError)
}

// --- [MODELS] --------------------------------------------------------------------------

@Observable final class AccountModel: Identifiable, Codable {
    private enum CodingKeys: CodingKey { case credentialID, signIn, usage, usageIsStale }

    static let usageReadSpacing: (active: Duration, inactive: Duration) = (.seconds(180), .seconds(1800))

    nonisolated let id: UUID
    nonisolated let provider: Provider
    private let credentialID: UUID?
    private(set) var identity: AccountIdentity
    var account: Account { Account(id: id, provider: provider, identity: identity) }
    var credential: Account { Account(id: credentialID ?? id, provider: provider, identity: identity) }
    var signIn: SignInCause?
    var usage: UsageState
    var isActive: Bool = false
    var running: (token: UUID, kind: AccountOperation, task: Task<Void, Never>)?
    var failure: FailureRecord?

    init(account: Account, usage: UsageState, signIn: SignInCause? = nil, credentialID: UUID? = nil) {
        (id, provider, identity, self.usage, self.signIn) = (account.id, account.provider, account.identity, usage, signIn)
        self.credentialID = credentialID
    }

    func update(_ current: AccountIdentity) throws(AccountError) {
        switch current {
        case _ where identity.isSameAccount(as: current): identity = identity.enrich(email: current.email, plan: current.plan, workspaceName: current.workspaceName)
        default: throw .init(provider, .activeAccountChanged)
        }
    }

    convenience init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        let signIn = try fields.decodeIfPresent(SignInCause.self, forKey: .signIn)
        let usage = try fields.decodeIfPresent(AccountUsage.self, forKey: .usage)
        let isStale = (try fields.decodeIfPresent(Bool.self, forKey: .usageIsStale) ?? false) || signIn != nil
        try self.init(
            account: Account(from: decoder), usage: usage.map(isStale ? UsageState.stale : UsageState.current) ?? .unavailable, signIn: signIn,
            credentialID: fields.decodeIfPresent(UUID.self, forKey: .credentialID))
    }

    func encode(to encoder: any Encoder) throws {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try account.encode(to: encoder)
        try fields.encodeIfPresent(credentialID, forKey: .credentialID)
        try fields.encodeIfPresent(signIn, forKey: .signIn)
        try fields.encodeIfPresent(usage.usage, forKey: .usage)
        switch usage {
        case .stale: try fields.encode(true, forKey: .usageIsStale)
        case .current, .unavailable: break
        }
    }

    var isBusy: Bool { running != nil }
    var isConnected: Bool { signInPresentation(at: .now).cause == nil }
    var acceptsOperation: Bool { running.map { running in running.kind == .refresh } ?? true }
    var canActivate: Bool { isConnected && acceptsOperation && !isActive }

    var knownSignInExpiry: Date? { signIn == nil ? usage.usage?.signInExpiresAt.flatMap { $0.timeIntervalSinceReferenceDate.isFinite ? $0 : nil } : nil }

    func signInPresentation(at now: Date) -> (cause: SignInCause?, expiresAt: Date?) {
        let expiry = knownSignInExpiry
        return switch expiry {
        case let date? where date <= now: (.expired(date), nil)
        default: (signIn, expiry)
        }
    }

    var usageReadAfter: Date? {
        usage.usage.flatMap { usage in
            let spaced = usage.observedAt.addingTimeInterval((isActive ? Self.usageReadSpacing.active : Self.usageReadSpacing.inactive) / .seconds(1))
            return usage.nextReset.map { reset in min(reset, spaced) } ?? spaced
        }
    }

    func recordUsage(_ reading: AccountUsage) { usage = .current(reading.retainingWindows(from: usage.usage)) }

    func needsUsage(at now: Date) -> Bool { !isBusy && (signInPresentation(at: now).cause != nil || usageReadAfter.map { $0 <= now } ?? true) }
}

struct FailureRecord {
    let operation: AccountOperation
    let cause: AccountError
    let repeats: Int

    init(operation: AccountOperation, cause: AccountError, after previous: Self?) {
        self.operation = operation
        self.cause = cause
        repeats = previous.map { previous in previous.operation == operation && previous.cause == cause ? previous.repeats + 1 : 0 } ?? 0
    }
}
