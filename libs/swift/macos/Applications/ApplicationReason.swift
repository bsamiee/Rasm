package import CasePaths
package import Encoding
package import Files
package import Foundation
package import ServiceManagement
package import System
package import Search

// --- [ERRORS] --------------------------------------------------------------------------

@CasePathable @ErrorReason package enum ApplicationReason: ClassifyingReason {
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

    package init(classifying error: any Error) {
        self = switch error {
        case let value as SearchError: .unmatched(value)
        case let value as DomainError<TrustReason>: .trust(value)
        case let value as DomainError<FileReason>: .file(value)
        case let value as Errno: .system(value)
        default: .foundation(error as NSError)
        }
    }
}
