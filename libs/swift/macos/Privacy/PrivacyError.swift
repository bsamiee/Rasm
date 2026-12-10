package import CasePaths
package import Errors
package import Foundation
package import System

// --- [ERRORS] --------------------------------------------------------------------------

package struct PrivacyError: ModuleError, Equatable {
    @CasePathable
    @ErrorReason
    package enum Reason {
        case denied(responsible: String?, settings: URL)
        case unknown(responsible: String?, settings: URL)
        case restricted(settings: URL)
        case notificationUnavailable
        case system(Errno)
        case notify(NotifyStatus)
    }

    package let subject: String
    package let reason: Reason

    package init(subject: String, reason: Reason) {
        (self.subject, self.reason) = (subject, reason)
    }

    package var recoverySuggestion: String? {
        switch reason {
            case .denied(let responsible, let settings), .unknown(let responsible, let settings):
                "Enable \(subject) permission for \(responsible ?? "this app") in System Settings (\(settings.absoluteString))."
            case .restricted(let settings):
                "\(subject) permission is restricted by policy; inspect System Settings (\(settings.absoluteString))."
            case .notificationUnavailable, .system, .notify:
                nil
        }
    }
}
