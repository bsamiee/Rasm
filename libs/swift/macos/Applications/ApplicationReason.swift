package import CasePaths
package import Errors
package import Files
package import Foundation
package import ServiceManagement
package import System
package import Trust

// --- [ERRORS] --------------------------------------------------------------------------

@CasePathable
@ErrorReason
package enum ApplicationReason {
    case absent
    case alreadyRunning
    case notRunning
    case outsideScope
    case refused
    case noExecutable
    case requiresApproval(NSError?)
    case registrationStatus(SMAppService.Status, underlying: NSError?)
    case unmatched(SearchError)
    case trust(DomainError<TrustReason>)
    case file(DomainError<FileReason>)
    case system(Errno)
    case foundation(NSError)
}

extension DomainError where Reason == ApplicationReason {
    package init(subject: String, _ error: any Error) {
        self =
            switch error {
                case let error as Self: error
                case let error as DomainError<TrustReason>: Self(subject: subject, reason: .trust(error))
                case let error as DomainError<FileReason>: Self(subject: subject, reason: .file(error))
                case let error as Errno: Self(subject: subject, reason: .system(error))
                default: Self(subject: subject, reason: .foundation(error as NSError))
            }
    }
}
