package import CasePaths
package import Errors
package import Foundation
package import ServiceManagement
package import System
package import Trust

// --- [ERRORS] --------------------------------------------------------------------------

package struct LaunchdError: ModuleError, Equatable {
    @CasePathable
    @ErrorReason
    package enum Reason {
        case noExecutable
        case requiresApproval(NSError?)
        case registrationStatus(SMAppService.Status, underlying: NSError?)
        case trust(TrustError)
        case system(Errno)
        case foundation(NSError)
    }

    package let subject: String
    package let reason: Reason

    package init(subject: String, reason: Reason) {
        (self.subject, self.reason) = (subject, reason)
    }
}
