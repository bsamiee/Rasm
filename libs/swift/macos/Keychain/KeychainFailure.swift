package import CasePaths
package import Encoding
package import Foundation
import Security

// --- [ERRORS] --------------------------------------------------------------------------

package struct KeychainFailure: ModuleError, Equatable {
    @CasePathable
    package enum Reason: Equatable, Sendable {
        case security(SecurityStatus, NSError?)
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
                default: .security(SecurityStatus(status), error.map { failure in failure as NSError })
            }
        self.init(subject: subject, reason: reason)
    }

    package var errorUserInfo: [String: Any] {
        let entry: (status: SecurityStatus, error: NSError?)? =
            switch reason {
                case .security(let status, let error): (status, error)
                case .itemNotFound: (SecurityStatus(errSecItemNotFound), nil)
                case .duplicateItem: (SecurityStatus(errSecDuplicateItem), nil)
                case .authenticationFailed: (SecurityStatus(errSecAuthFailed), nil)
                case .userCanceled: (SecurityStatus(errSecUserCanceled), nil)
                case .interactionNotAllowed: (SecurityStatus(errSecInteractionNotAllowed), nil)
                case .invalidData: nil
            }
        guard let entry else { return [:] }
        return [NSUnderlyingErrorKey: entry.error ?? entry.status.error]
    }
}
