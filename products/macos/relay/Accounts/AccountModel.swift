internal import Foundation
internal import Observation

// --- [TYPES] ---------------------------------------------------------------------------

enum StorageState: Equatable, Sendable {
    case loading
    case available
    case unavailable(AccountError)
}

// --- [MODELS] --------------------------------------------------------------------------

@Observable
final class AccountModel: Codable {
    private enum CodingKeys: CodingKey {
        case signIn, usage
    }

    static let usageReadSpacing: (active: Duration, inactive: Duration) = (.seconds(180), .seconds(1800))

    var account: Account
    var signIn: SignInCause?
    var usage: UsageState
    var isActive: Bool = false
    var running: (token: UUID, kind: AccountOperation, task: Task<Void, Never>)?
    @ObservationIgnored var failure: FailureRecord?

    init(account: Account, usage: UsageState, signIn: SignInCause? = nil) {
        (self.account, self.usage, self.signIn) = (account, usage, signIn)
    }

    convenience init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        let signIn = try fields.decodeIfPresent(SignInCause.self, forKey: .signIn)
        let usage = try fields.decodeIfPresent(AccountUsage.self, forKey: .usage)
        try self.init(
            account: Account(from: decoder),
            usage: usage.map(signIn == nil ? UsageState.current : UsageState.stale) ?? .unavailable,
            signIn: signIn,
        )
    }

    func encode(to encoder: any Encoder) throws {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try account.encode(to: encoder)
        try fields.encodeIfPresent(signIn, forKey: .signIn)
        try fields.encodeIfPresent(usage.usage, forKey: .usage)
    }

    var isBusy: Bool { running != nil }
    var isConnected: Bool { signIn == nil }
    var acceptsOperation: Bool { running.map { running in running.kind == .refresh } ?? true }
    var canActivate: Bool { isConnected && acceptsOperation && !isActive }

    var usageReadAfter: Date? {
        usage.usage.map { usage in
            let spaced = usage.observedAt.addingTimeInterval((isActive ? Self.usageReadSpacing.active : Self.usageReadSpacing.inactive) / .seconds(1))
            return usage.nextReset.map { reset in min(reset, spaced) } ?? spaced
        }
    }

    func needsUsage(at now: Date) -> Bool {
        !isBusy && (!isConnected || usageReadAfter.map { $0 <= now } ?? true)
    }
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
