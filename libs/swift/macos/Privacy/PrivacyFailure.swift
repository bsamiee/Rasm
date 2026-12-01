package import CasePaths
package import Encoding
package import Foundation

// --- [ERRORS] --------------------------------------------------------------------------

package struct PrivacyFailure: ModuleError, Equatable {
    @CasePathable
    package enum Reason: Equatable, Sendable {
        case noGrant(settings: URL?)
        case parentLacksGrant(parent: String?, settings: URL?)
    }

    package let subject: String
    package let reason: Reason

    package init(subject: String, reason: Reason) {
        self.subject = subject
        self.reason = reason
    }
}
