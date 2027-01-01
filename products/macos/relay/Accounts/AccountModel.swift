internal import Encoding
internal import Foundation
internal import Logging
internal import Observation

// --- [TYPES] ---------------------------------------------------------------------------

nonisolated struct AccountRecord: Equatable, Identifiable, Sendable {
    var account: Account
    var usage: AccountUsage?
    var usageIsStale = false
    var signIn: SignInCause?

    var id: UUID { account.id }
    var provider: Provider { account.provider }
    var knownSignInExpiry: Date? { (signIn == nil ? usage?.signInExpiresAt : nil).flatMap { expiry in expiry.timeIntervalSinceReferenceDate.isFinite ? expiry : nil } }
}

nonisolated extension AccountRecord: Codable {
    private enum CodingKeys: CodingKey { case id, provider, signIn, usage, usageIsStale }

    init(from decoder: any Decoder) throws(any Error) {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        let signIn = try fields.decodeIfPresent(SignInCause.self, forKey: .signIn)
        let isStale = try fields.decodeIfPresent(Bool.self, forKey: .usageIsStale) ?? false
        self = try Self(
            account: Account(id: fields.decode(UUID.self, forKey: .id), provider: fields.decode(Provider.self, forKey: .provider), identity: AccountIdentity(from: decoder)),
            usage: fields.decodeIfPresent(AccountUsage.Reported<AccountUsage>.self, forKey: .usage)?.value, usageIsStale: isStale || signIn != nil, signIn: signIn)
    }

    func encode(to encoder: any Encoder) throws(any Error) {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try account.identity.encode(to: encoder)
        try fields.encode(id, forKey: .id)
        try fields.encode(provider, forKey: .provider)
        try fields.encodeIfPresent(signIn, forKey: .signIn)
        try fields.encodeIfPresent(usage, forKey: .usage)
        try fields.encodeIfPresent(usage != nil && usageIsStale ? true : nil, forKey: .usageIsStale)
    }
}

@dynamicMemberLookup @Observable final class AccountModel: Identifiable {
    nonisolated let id: UUID
    var record: AccountRecord
    var isActive = false
    var running: AccountOperation.Run?
    var switchFailure: FailureRecord?
    var lastFailure: FailureRecord?
    @ObservationIgnored private var usageReadAt: Date?

    init(_ record: AccountRecord) { (id, self.record) = (record.id, record) }

    subscript<Value>(dynamicMember field: KeyPath<AccountRecord, Value>) -> Value { record[keyPath: field] }

    var failure: FailureRecord? { switchFailure ?? lastFailure }
    var loginStore: LoginStore { isActive ? .active : .saved(id) }
    var refresh: AccountOperation.Run? { running.flatMap { run in run.kind == .refresh ? run : nil } }
    var acceptsOperation: Bool { running == nil || refresh != nil }

    var pendingUsage: (reset: Date?, retry: Date?) {
        let reset = record.usage?.nextReset(after: usageReadAt)
        switch (lastFailure, usageReadAt) {
        case (let failure?, let read?) where failure.operation == .refresh:
            let spacing = RefreshSchedule.spacing
            let earliest = read.addingTimeInterval(spacing.active / .seconds(1))
            let refill = reset.map { max($0, earliest) }
            let retry = failure.isConfirmed ? read.addingTimeInterval(spacing.inactive / .seconds(1)) : earliest
            return failure.cause.isTransient ? (nil, min(refill ?? retry, retry)) : (refill, nil)
        default: return (reset, nil)
        }
    }

    func isConnected(at now: Date) -> Bool { signInPresentation(at: now).cause == nil }

    func signInPresentation(at now: Date) -> (cause: SignInCause?, expiresAt: Date?) {
        switch record.knownSignInExpiry {
        case let expiry? where expiry <= now: (.expired(expiry), nil)
        case let expiry: (record.signIn, expiry)
        }
    }

    func update(_ current: AccountIdentity) throws(AccountError) {
        record.account.identity = try AccountError.require(record.account.identity.enriched(by: current), or: .activeAccountChanged(record.provider))
    }

    func finish(_ token: UUID) { running = running?.token == token ? nil : running }

    func recordUsage(_ reading: AccountUsage, at now: Date) {
        (record.usage, record.usageIsStale) = (reading.retainingWindows(from: record.usage), false)
        usageReadAt = now
    }

    func recordRefusedUsage(_ failure: AccountError, at now: Date) -> AccountError {
        usageReadAt = now
        switch failure {
        case .usageUnavailable(let provider, let blocks, let spend) where !blocks.isEmpty || spend != nil:
            record.usage = (record.usage ?? AccountUsage(observedAt: now)).updating(blocks: blocks, unlimitedSpend: spend)
            return .usageUnavailable(provider)
        default: return failure
        }
    }

    func confirmUsage(_ isCurrent: Bool) { record.usageIsStale = record.usageIsStale || !isCurrent }

    func recordSignIn() {
        (lastFailure, switchFailure, usageReadAt) = (nil, nil, nil)
        record.usage?.signInExpiresAt = nil
        record.usageIsStale = true
    }

    func currentUsage(at now: Date) -> AccountUsage? { !record.usageIsStale && isConnected(at: now) ? record.usage : nil }

    func meters(at now: Date) -> some RandomAccessCollection<(window: RateLimitWindow, isFresh: Bool)> {
        let current = currentUsage(at: now)
        let windows = record.usage.map { $0.displayedWindows(at: current == nil ? $0.observedAt : now) } ?? []
        return windows.lazy.map { window in (window: window, isFresh: current?.isCurrent(window) == true) }
    }

    func needsUsage(at now: Date, spacing: Duration = RefreshSchedule.spacing.inactive) -> Bool {
        running == nil
            && (usageReadAt ?? record.usage?.observedAt).map { read in
                let pending = pendingUsage
                let regular = read.addingTimeInterval((isActive ? RefreshSchedule.spacing.active : spacing) / .seconds(1))
                let due = pending.retry ?? min(regular, pending.reset ?? regular)
                return now < read || now >= due
            } ?? true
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

    var isConfirmed: Bool { repeats >= confirming }

    var level: Logger.Level {
        switch repeats {
        case ..<confirming: .info
        case confirming: .error
        default: .debug
        }
    }

    private var confirming: Int { operation == .refresh && cause.isTransient ? 1 : 0 }
}
