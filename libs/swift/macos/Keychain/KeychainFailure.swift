package import CasePaths
package import Encoding
package import Foundation
import Security

// --- [ERRORS] --------------------------------------------------------------------------

package struct KeychainFailure: ModuleError, Equatable {
    package struct Status: Equatable, Sendable, StatusCode {
        package let code: OSStatus
        package let name: String

        package init(_ code: OSStatus) {
            (self.code, name) = (code, SecCopyErrorMessageString(code, nil) as String? ?? Self.constant(of: code))
        }
    }

    @CasePathable
    package enum Reason: Equatable, Sendable {
        case security(Status, NSError?)
        case itemNotFound
        case duplicateItem
        case authenticationFailed
        case userCanceled
        case interactionNotAllowed
        case invalidData
    }

    package let subject: String
    package let reason: Reason

    package init(subject: String, reason: Reason) {
        (self.subject, self.reason) = (subject, reason)
    }

    package init(subject: String, status: OSStatus, error: CFError? = nil) {
        let reason: Reason =
            switch status {
                case errSecItemNotFound: .itemNotFound
                case errSecDuplicateItem: .duplicateItem
                case errSecAuthFailed: .authenticationFailed
                case errSecUserCanceled: .userCanceled
                case errSecInteractionNotAllowed: .interactionNotAllowed
                default: .security(Status(status), error.map { failure in failure as NSError })
            }
        self.init(subject: subject, reason: reason)
    }

    package var errorUserInfo: [String: Any] {
        let entry: (status: Status, error: NSError?)? =
            switch reason {
                case .security(let status, let error): (status, error)
                case .itemNotFound: (Status(errSecItemNotFound), nil)
                case .duplicateItem: (Status(errSecDuplicateItem), nil)
                case .authenticationFailed: (Status(errSecAuthFailed), nil)
                case .userCanceled: (Status(errSecUserCanceled), nil)
                case .interactionNotAllowed: (Status(errSecInteractionNotAllowed), nil)
                case .invalidData: nil
            }
        guard let entry else { return [:] }
        let underlying = entry.error ?? NSError(domain: NSOSStatusErrorDomain, code: Int(entry.status.code), userInfo: [NSLocalizedDescriptionKey: entry.status.name])
        return [NSUnderlyingErrorKey: underlying]
    }
}
