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
        let status: (code: OSStatus, error: NSError?)? =
            switch reason {
                case .security(let status, let error): (status.code, error)
                case .itemNotFound: (errSecItemNotFound, nil)
                case .duplicateItem: (errSecDuplicateItem, nil)
                case .authenticationFailed: (errSecAuthFailed, nil)
                case .userCanceled: (errSecUserCanceled, nil)
                case .interactionNotAllowed: (errSecInteractionNotAllowed, nil)
                case .invalidData: nil
            }
        guard let status else { return [:] }
        let underlying = status.error ?? NSError(domain: NSOSStatusErrorDomain, code: Int(status.code), userInfo: [NSLocalizedDescriptionKey: Status(status.code).name])
        return [NSUnderlyingErrorKey: underlying]
    }
}
