package import CasePaths
package import Encoding
package import Foundation
import Security
package import System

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
        case authFailed
        case invalidData
        case system(Errno)
        case foundation(NSError)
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
                case errSecAuthFailed, errSecUserCanceled, errSecInteractionNotAllowed: .authFailed
                default: .security(Status(status), error.map { failure in failure as NSError })
            }
        self.init(subject: subject, reason: reason)
    }

    package init(subject: String, _ error: any Error) {
        self =
            switch error {
                case let error as Self: error
                case let error as Errno: Self(subject: subject, reason: .system(error))
                default: Self(subject: subject, reason: .foundation(error as NSError))
            }
    }

    package var errorUserInfo: [String: Any] {
        switch reason {
            case .security(let status, let error):
                [NSUnderlyingErrorKey: error ?? NSError(domain: NSOSStatusErrorDomain, code: Int(status.code), userInfo: [NSLocalizedDescriptionKey: status.name])]
            case .system(let error as any Error), .foundation(let error as any Error):
                [NSUnderlyingErrorKey: error]
            case .itemNotFound, .duplicateItem, .authFailed, .invalidData: [:]
        }
    }
}
