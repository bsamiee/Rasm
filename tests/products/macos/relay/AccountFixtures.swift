internal import Foundation

@testable internal import Relay

// --- [FIXTURES] ------------------------------------------------------------------------

extension Account {
    static func named(_ email: String, with provider: Provider = .claude, id: UUID = UUID(), plan: String? = nil) throws -> Self {
        Self(id: id, provider: provider, identity: try AccountIdentity(accountID: email, organizationID: nil, email: email, plan: plan))
    }
}
