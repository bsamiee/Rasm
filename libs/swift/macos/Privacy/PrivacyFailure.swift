package import CasePaths
package import Encoding
package import Foundation
package import System

// --- [ERRORS] --------------------------------------------------------------------------

package struct PrivacyFailure: ModuleError, Equatable {
    @CasePathable
    package enum Reason: Equatable, Sendable {
        case denied(responsible: String?, settings: URL)
        case unknown(responsible: String?, settings: URL)
        case restricted(settings: URL)
        case system(Errno)
    }

    package let subject: String
    package let reason: Reason

    package init(subject: String, reason: Reason) {
        (self.subject, self.reason) = (subject, reason)
    }

    package var errorUserInfo: [String: Any] {
        switch reason {
            case .denied, .unknown, .restricted: [:]
            case .system(let error): [NSUnderlyingErrorKey: error]
        }
    }
}
