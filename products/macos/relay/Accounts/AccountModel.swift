internal import Encoding
internal import Foundation
internal import Observation
internal import OrderedCollections

// --- [TYPES] ---------------------------------------------------------------------------

enum StorageState: Equatable, Sendable {
    case loading
    case available
    case unavailable(DomainError<AccountReason>)
}

// --- [MODELS] --------------------------------------------------------------------------

@Observable final class AccountModel: Identifiable, Codable {
    private enum CodingKeys: CodingKey { case signIn, usage }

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

    init(account: Account, usage: UsageState, signIn: SignInCause? = nil) {
        (id, provider, identity, self.usage, self.signIn) = (account.id, account.provider, account.identity, usage, signIn)
    }

    func update(_ current: AccountIdentity) throws(DomainError<AccountReason>) {
        switch identity.isSameAccount(as: current) {
        case true: identity = current
        case false: throw .init(provider, .activeAccountChanged)
        }
    }

    convenience init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        let signIn = try fields.decodeIfPresent(SignInCause.self, forKey: .signIn)
        let usage = try fields.decodeIfPresent(AccountUsage.self, forKey: .usage)
        try self.init(account: Account(from: decoder), usage: usage.map(signIn == nil ? UsageState.current : UsageState.stale) ?? .unavailable, signIn: signIn)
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
        usage.usage.flatMap { usage in
            let spaced = usage.observedAt.addingTimeInterval((isActive ? Self.usageReadSpacing.active : Self.usageReadSpacing.inactive) / .seconds(1))
            return usage.windows.isEmpty ? nil : usage.nextReset.map { reset in min(reset, spaced) } ?? spaced
        }
    }

    func needsUsage(at now: Date) -> Bool { !isBusy && (!isConnected || usageReadAfter.map { $0 <= now } ?? true) }
}

struct FailureRecord {
    let operation: AccountOperation
    let cause: DomainError<AccountReason>
    let repeats: Int

    init(operation: AccountOperation, cause: DomainError<AccountReason>, after previous: Self?) {
        self.operation = operation
        self.cause = cause
        repeats = previous.map { previous in previous.operation == operation && previous.cause == cause ? previous.repeats + 1 : 0 } ?? 0
    }
}
