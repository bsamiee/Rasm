internal import Fixtures
internal import Foundation

@testable internal import Relay

// --- [FIXTURES] ------------------------------------------------------------------------

extension AccountIdentity { init(email: String, plan: String? = nil) throws(AccountError) { try self.init(accountID: email, organizationID: nil, email: email, plan: plan) } }

extension Account {
    init(_ email: String, provider: Provider = .claude, plan: String? = nil) throws(AccountError) { self.init(id: UUID(), provider: provider, identity: try .init(email: email, plan: plan)) }
}

extension RateLimitWindow {
    init(_ percent: Double, kind: RateLimitKind = .weekly, resetsIn seconds: TimeInterval? = nil, observedAt: Date = .testEpoch) throws(AccountError) {
        try self.init(kind: kind, percent: percent, resetsAt: seconds.map(observedAt.addingTimeInterval), observedAt: observedAt)
    }
}
