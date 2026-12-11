package import CasePaths
package import CoreFoundation
package import Errors
package import Foundation
package import LightweightCodeRequirements
package import Processes
internal import Security
package import System

// --- [ERRORS] --------------------------------------------------------------------------

@CasePathable
@ErrorReason
package enum TrustReason {
    case absent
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
}

extension DomainError where Reason == TrustReason {
    package init(subject: String, status: OSStatus, error: CFError? = nil) {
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

    package init(subject: String, cfError error: CFError) {
        let domain: CFErrorDomain? = CFErrorGetDomain(error)
        let code: CFIndex = CFErrorGetCode(error)
        let reason: TrustReason =
            switch domain {
                case kCFErrorDomainPOSIX: .system(Errno(rawValue: Int32(truncatingIfNeeded: code)))
                case kCFErrorDomainOSStatus: .security(SecurityStatus(OSStatus(truncatingIfNeeded: code)), error as NSError)
                default: .foundation(error as NSError)
            }
        self.init(subject: subject, reason: reason)
    }

    package init(subject: String, _ error: any Error) {
        self =
            switch error {
                case let error as Self: error
                case let error as DomainError<ProcessReason>: Self(subject: subject, reason: .process(error))
                case let error as ConstraintError: Self(subject: subject, reason: .constraint(error))
                case let error as Errno: Self(subject: subject, reason: .system(error))
                default: Self(subject: subject, reason: .foundation(error as NSError))
            }
    }
}
