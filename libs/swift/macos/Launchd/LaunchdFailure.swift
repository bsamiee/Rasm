package import CasePaths
package import Encoding
package import Foundation
package import Privacy
package import Processes
package import System

// --- [ERRORS] --------------------------------------------------------------------------

package struct LaunchdFailure: ModuleError, Equatable {
    @CasePathable
    package enum Reason: Equatable, Sendable {
        case privacy(PrivacyFailure)
        case noExecutable
        case awaitsLoginItemApproval
        case process(ProcessFailure)
        case system(Errno)
        case foundation(NSError)
        case cancelled
    }

    package let subject: String
    package let reason: Reason

    package init(subject: String, reason: Reason) {
        self.subject = subject
        self.reason = reason
    }

    package var errorUserInfo: [String: Any] {
        switch reason {
            case .privacy(let failure): [NSUnderlyingErrorKey: failure]
            case .process(let failure): [NSUnderlyingErrorKey: failure]
            case .system(let error): [NSUnderlyingErrorKey: error]
            case .foundation(let error): [NSUnderlyingErrorKey: error]
            case .noExecutable, .awaitsLoginItemApproval, .cancelled: [:]
        }
    }
}
