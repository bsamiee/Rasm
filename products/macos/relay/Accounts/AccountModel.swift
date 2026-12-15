internal import CasePathsCore
internal import Encoding
internal import Foundation
internal import Observation
internal import OrderedCollections

// --- [TYPES] ---------------------------------------------------------------------------

enum StorageState: Sendable {
    case loading
    case available
    case unavailable(AccountError)
}

// --- [MODELS] --------------------------------------------------------------------------

@Observable final class AccountModel: Identifiable, Codable {
    private enum CodingKeys: CodingKey { case signIn, usage, usageIsStale }

    static let usageReadSpacing: (active: Duration, inactive: Duration) = (.seconds(180), .seconds(1800))

    nonisolated let id: UUID
    nonisolated let provider: Provider
    private(set) var identity: AccountIdentity
    var account: Account { Account(id: id, provider: provider, identity: identity) }
    var signIn: SignInCause?
    var usage: UsageState
    var isActive: Bool = false
    var running: (token: UUID, kind: AccountOperation, task: Task<Void, Never>)?
    var failure: FailureRecord?
    @ObservationIgnored var usageReadAt: Date?

    init(account: Account, usage: UsageState, signIn: SignInCause? = nil) { (id, provider, identity, self.usage, self.signIn) = (account.id, account.provider, account.identity, usage, signIn) }

    func update(_ current: AccountIdentity) throws(AccountError) {
        switch current {
        case _ where identity.isSameAccount(as: current): identity = identity.enrich(email: current.email, plan: current.plan, workspaceName: current.workspaceName)
        default: throw AccountError(.activeAccountChanged(provider))
        }
    }

    convenience init(from decoder: any Decoder) throws(DecodingError) {
        let (account, usage, signIn) = try DecodingError.converting(at: decoder.codingPath) {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            let signIn = try fields.decodeIfPresent(SignInCause.self, forKey: .signIn)
            let usage = try fields.decodeIfPresent(AccountUsage.self, forKey: .usage)
            let isStale = (try fields.decodeIfPresent(Bool.self, forKey: .usageIsStale) ?? false) || signIn != nil
            return try (Account(from: decoder), usage.map(isStale ? UsageState.stale : UsageState.current) ?? .unavailable, signIn)
        }
        self.init(account: account, usage: usage, signIn: signIn)
    }

    func encode(to encoder: any Encoder) throws(EncodingError) {
        try EncodingError.converting(self, at: encoder.codingPath) {
            var fields = encoder.container(keyedBy: CodingKeys.self)
            try account.encode(to: encoder)
            try fields.encodeIfPresent(signIn, forKey: .signIn)
            try fields.encodeIfPresent(usage.usage, forKey: .usage)
            try fields.encodeIfPresent(usage.is(\.stale) ? true : nil, forKey: .usageIsStale)
        }
    }

    var loginStore: LoginStore { isActive ? .active : .saved(id) }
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

    private var usageReadAfter: Date? {
        [usage.usage?.observedAt, usageReadAt].compactMap(\.self).max().map { read in
            let spacing = isActive || failure?.cause.isTransient == true ? Self.usageReadSpacing.active : Self.usageReadSpacing.inactive
            let spaced = read.addingTimeInterval(spacing / .seconds(1))
            return usage.usage?.nextReset.flatMap { reset in reset > read ? min(reset, spaced) : nil } ?? spaced
        }
    }

    func recordUsage(_ reading: AccountUsage) { usage = .current(reading.retainingWindows(from: usage.usage)) }

    func needsUsage(at now: Date) -> Bool { !isBusy && usageReadAfter.map { due in due <= now } ?? true }
}

struct FailureRecord {
    let operation: AccountOperation
    let cause: AccountError
    let repeats: Int

    init(operation: AccountOperation, cause: AccountError, after previous: Self?) {
        self.operation = operation
        self.cause = cause
        repeats =
            previous.map { previous in
                let recurs = previous.cause.reason.wireCase == cause.reason.wireCase || previous.cause.isTransient && cause.isTransient
                return previous.operation == operation && recurs ? previous.repeats + 1 : 0
            } ?? 0
    }

    private var confirming: Int { operation == .refresh && cause.isTransient ? 1 : 0 }

    var isConfirmed: Bool { repeats >= confirming }

    var isNews: Bool { repeats == confirming }
}
