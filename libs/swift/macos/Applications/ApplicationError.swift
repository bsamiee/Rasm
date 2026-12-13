package import CasePaths
package import Encoding
package import Files
package import Foundation
package import ServiceManagement
package import System
package import Search

// --- [ERRORS] --------------------------------------------------------------------------

@ErrorStorage package struct ApplicationError: ClassifyingError {
    @CasePathable @ErrorReason package enum Reason {
        case absent
        case alreadyRunning
        case notRunning
        case outsideScope
        case refused
        case noExecutable
        case requiresApproval(NSError?)
        case registrationStatus(SMAppService.Status, underlying: NSError?)
        case unmatched(SearchError)
        case trust(TrustError)
        case file(FileError)
        case system(Errno)
        case foundation(NSError)
    }

    package init(subject: String, classifying error: any Error) {
        self.subject = subject
        self.reason =
            switch error {
            case let value as SearchError: .unmatched(value)
            case let value as TrustError: .trust(value)
            case let value as FileError: .file(value)
            case let value as Errno: .system(value)
            default: .foundation(error as NSError)
            }
    }
}
