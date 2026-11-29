package import CasePaths
import Foundation
package import Errors

// --- [ERRORS] --------------------------------------------------------------------------

package struct PrivacyFailure: ModuleError, Equatable {
    @CasePathable
    package enum Reason: Equatable, Sendable {
        case noGrant(pane: String, settings: String)
        case parentLacksGrant(pane: String, parent: String?, settings: String)
    }

    package let subject: String
    package let reason: Reason

    package init(subject: String, reason: Reason) {
        self.subject = subject
        self.reason = reason
    }
}
