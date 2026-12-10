package import CasePaths
package import Errors
package import Files
package import Foundation
package import System
package import Trust

// --- [ERRORS] --------------------------------------------------------------------------

package struct ApplicationError: ModuleError, Equatable {
    @CasePathable
    @ErrorReason
    package enum Reason {
        case absent
        case alreadyRunning
        case notRunning
        case outsideScope
        case refused
        case unmatched(SearchError)
        case trust(TrustError)
        case file(FileError)
        case system(Errno)
        case foundation(NSError)
    }

    package let subject: String
    package let reason: Reason

    package init(subject: String, reason: Reason) {
        (self.subject, self.reason) = (subject, reason)
    }

    package init(subject: String, _ error: any Error) {
        self =
            switch error {
                case let error as Self: error
                case let error as TrustError: Self(subject: subject, reason: .trust(error))
                case let error as FileError: Self(subject: subject, reason: .file(error))
                case let error as Errno: Self(subject: subject, reason: .system(error))
                default: Self(subject: subject, reason: .foundation(error as NSError))
            }
    }
}
