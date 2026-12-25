internal import CasePathsCore
internal import Encoding
internal import Foundation
internal import Observation

// --- [TYPES] ---------------------------------------------------------------------------

@Observable final class AccountModel: Identifiable, Codable {
    private enum CodingKeys: CodingKey { case signIn, usage, usageIsStale }

    nonisolated let id: UUID
    private(set) var account: Account
    private(set) var usage: AccountUsage?
    private(set) var usageIsStale: Bool
    var signIn: SignInCause?
    var isActive = false
    var running: (token: UUID, kind: AccountOperation, task: Task<Void, Never>)?
    var failure: FailureRecord?
    @ObservationIgnored private var usageReadAt: Date?

    init(_ account: Account, usage: AccountUsage? = nil, isStale: Bool = false, signIn: SignInCause? = nil) {
        (id, self.account, self.usage, usageIsStale, self.signIn) = (account.id, account, usage, isStale, signIn)
    }

    convenience init(from decoder: any Decoder) throws(any Error) {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        let signIn = try fields.decodeIfPresent(SignInCause.self, forKey: .signIn)
        let isStale = try fields.decodeIfPresent(Bool.self, forKey: .usageIsStale) ?? false
        try self.init(Account(from: decoder), usage: fields.decodeIfPresent(AccountUsage.Reported<AccountUsage>.self, forKey: .usage)?.value, isStale: isStale || signIn != nil, signIn: signIn)
    }

    var provider: Provider { account.provider }
    var loginStore: LoginStore { isActive ? .active : .saved(id) }
    func isConnected(at now: Date) -> Bool { signInPresentation(at: now).cause == nil }
    var acceptsOperation: Bool { running == nil || running?.kind == .refresh }
    func canActivate(at now: Date) -> Bool { isConnected(at: now) && acceptsOperation && !isActive }

    var knownSignInExpiry: Date? { (signIn == nil ? usage?.signInExpiresAt : nil).flatMap { expiry in expiry.timeIntervalSinceReferenceDate.isFinite ? expiry : nil } }

    func signInPresentation(at now: Date) -> (cause: SignInCause?, expiresAt: Date?) {
        switch knownSignInExpiry {
        case let expiry? where expiry <= now: (.expired(expiry), nil)
        case let expiry: (signIn, expiry)
        }
    }

    func update(_ current: AccountIdentity) throws(AccountError) {
        switch account.identity.enriched(by: current) {
        case let enriched?: account.identity = enriched
        case nil: throw AccountError.activeAccountChanged(provider)
        }
    }

    func finish(_ token: UUID) { running = running?.token == token ? nil : running }

    // --- [USAGE]

    func recordUsage(_ reading: AccountUsage, at now: Date) { (usage, usageIsStale, usageReadAt) = (reading.retainingWindows(from: usage), false, now) }

    func recordRefusedUsage(at now: Date) { usageReadAt = now }

    func confirmUsage(_ isCurrent: Bool) { usageIsStale = usageIsStale || !isCurrent }

    func recordSignIn() {
        usage?.signInExpiresAt = nil
        usageIsStale = true
    }

    func usedFraction(at now: Date) -> Double { usageIsStale ? 0 : usage?.displayedWindows(at: now).lazy.filter { window in !window.hasReset(at: now) }.map(\.fraction).max() ?? 0 }

    var pendingReset: Date? { usage?.nextReset(after: usageReadAt) }

    func needsUsage(at now: Date, spacing: Duration = RefreshSchedule.spacing.inactive) -> Bool {
        let active = RefreshSchedule.spacing.active
        let interval: Duration =
            switch failure {
            case nil: isActive ? min(active, spacing) : spacing
            case let failure?: isActive || failure.cause.isTransient ? active : max(active, spacing)
            }
        return running == nil
            && (usageReadAt ?? usage?.observedAt).map { read in
                let spaced = read.addingTimeInterval(interval / .seconds(1))
                return !(read..<min(spaced, pendingReset ?? spaced)).contains(now)
            } ?? true
    }

    // --- [ENCODING]

    func encode(to encoder: any Encoder) throws(any Error) {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try account.encode(to: encoder)
        try fields.encodeIfPresent(signIn, forKey: .signIn)
        try fields.encodeIfPresent(usage, forKey: .usage)
        try fields.encodeIfPresent(usage != nil && usageIsStale ? true : nil, forKey: .usageIsStale)
    }
}

struct FailureRecord {
    let operation: AccountOperation
    let cause: AccountError
    let repeats: Int

    init(operation: AccountOperation, cause: AccountError, after previous: Self?) {
        (self.operation, self.cause) = (operation, cause)
        repeats =
            switch previous {
            case let previous? where previous.operation == operation && (previous.cause.reason == cause.reason || previous.cause.isTransient && cause.isTransient): previous.repeats + 1
            case .some, nil: 0
            }
    }

    private var confirming: Int { operation == .refresh && cause.isTransient ? 1 : 0 }

    var isConfirmed: Bool { repeats >= confirming }

    var isNews: Bool { repeats == confirming }
}
