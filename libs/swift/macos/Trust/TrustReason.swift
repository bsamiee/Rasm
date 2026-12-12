package import CasePaths
package import Errors
package import Foundation
package import LightweightCodeRequirements
package import Processes
internal import Security
package import System

// --- [ERRORS] --------------------------------------------------------------------------

package struct SecurityStatus: StatusCode {
    package let code: OSStatus

    package init(_ code: OSStatus) { self.code = code }

    package static var errorDomain: String { NSOSStatusErrorDomain }

    package var name: String { (SecCopyErrorMessageString(code, nil) as String?) ?? String(code) }
}

@CasePathable @ErrorReason package enum TrustReason {
    case itemNotFound
    case duplicateItem
    case authenticationFailed
    case userCanceled
    case interactionNotAllowed
    case invalidData
    case security(SecurityStatus, NSError?)
    case constraint(ConstraintError)
    case process(DomainError<ProcessReason>)
    case system(Errno)
    case foundation(NSError)

    package static func lifting(_ error: any Error, subject: String) -> DomainError<Self>? {
        let failure = error as NSError
        return switch failure.domain {
        case NSPOSIXErrorDomain: DomainError(subject: subject, reason: .system(Errno(rawValue: Int32(truncatingIfNeeded: failure.code))))
        case NSOSStatusErrorDomain: DomainError(subject: subject, status: OSStatus(truncatingIfNeeded: failure.code), error: failure)
        default: nil
        }
    }
}

extension DomainError where Reason == TrustReason {
    package init(subject: String, status: OSStatus, error: (any Error)? = nil) {
        let reason: TrustReason =
            switch status {
            case errSecItemNotFound: .itemNotFound
            case errSecDuplicateItem: .duplicateItem
            case errSecAuthFailed: .authenticationFailed
            case errSecUserCanceled: .userCanceled
            case errSecInteractionNotAllowed: .interactionNotAllowed
            default: .security(SecurityStatus(status), error.map { failure in failure as NSError })
            }
        self.init(subject: subject, reason: reason)
    }
}
