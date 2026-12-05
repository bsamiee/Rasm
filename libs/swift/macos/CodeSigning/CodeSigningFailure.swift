package import CasePaths
package import Encoding
package import Foundation
package import LightweightCodeRequirements
package import Processes
import Security
package import System

// --- [ERRORS] --------------------------------------------------------------------------

package struct CodeSigningFailure: ModuleError, Equatable {
    package struct Status: Equatable, Sendable, StatusCode {
        package let code: OSStatus
        package let name: String

        package init(_ code: OSStatus) {
            (self.code, name) = (code, SecCopyErrorMessageString(code, nil) as String? ?? Self.constant(of: code))
        }
    }

    @CasePathable
    package enum Reason: Equatable, Sendable {
        case absent
        case security(Status, NSError?)
        case constraint(ConstraintError)
        case process(ProcessFailure)
        case system(Errno)
        case foundation(NSError)
    }

    package let subject: String
    package let reason: Reason

    package init(subject: String, reason: Reason) {
        (self.subject, self.reason) = (subject, reason)
    }

    package init(subject: String, status: OSStatus, error: CFError? = nil) {
        self.init(subject: subject, reason: .security(Status(status), error.map { failure in failure as NSError }))
    }

    package init(subject: String, cfError error: CFError) {
        let domain: CFErrorDomain? = CFErrorGetDomain(error)
        let code: CFIndex = CFErrorGetCode(error)
        let reason: Reason =
            switch domain {
                case kCFErrorDomainPOSIX: .system(Errno(rawValue: Int32(truncatingIfNeeded: code)))
                case kCFErrorDomainOSStatus: .security(Status(OSStatus(truncatingIfNeeded: code)), error as NSError)
                default: .foundation(error as NSError)
            }
        self.init(subject: subject, reason: reason)
    }

    package init(subject: String, _ error: any Error) {
        self =
            switch error {
                case let error as Self: error
                case let error as ProcessFailure: Self(subject: subject, reason: .process(error))
                case let error as ConstraintError: Self(subject: subject, reason: .constraint(error))
                case let error as Errno: Self(subject: subject, reason: .system(error))
                default: Self(subject: subject, reason: .foundation(error as NSError))
            }
    }

    package var errorUserInfo: [String: Any] {
        switch reason {
            case .absent:
                [:]
            case .security(let status, let error):
                [NSUnderlyingErrorKey: error ?? NSError(domain: NSOSStatusErrorDomain, code: Int(status.code), userInfo: [NSLocalizedDescriptionKey: status.name])]
            case .constraint(let error as any Error), .process(let error as any Error), .system(let error as any Error), .foundation(let error as any Error):
                [NSUnderlyingErrorKey: error]
        }
    }
}
