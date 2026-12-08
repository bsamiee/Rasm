package import CasePaths
package import Encoding
package import Foundation
package import Host
package import System

// --- [ERRORS] --------------------------------------------------------------------------

package struct PrivacyFailure: ModuleError, Equatable {
    @CasePathable
    package enum Reason: Equatable, Sendable {
        case denied(responsible: String?, settings: URL)
        case unknown(responsible: String?, settings: URL)
        case restricted(settings: URL)
        case notificationServiceUnavailable
        case notificationNameLength(Int32)
        case notificationNameRead(expected: Int32, actual: Int32)
        case notificationNameEncoding
        case system(Errno)
        case notify(DarwinNotification.Failure)
    }

    package let subject: String
    package let reason: Reason

    package init(subject: String, reason: Reason) {
        (self.subject, self.reason) = (subject, reason)
    }

    package var errorUserInfo: [String: Any] {
        switch reason {
            case .denied, .unknown, .restricted, .notificationServiceUnavailable, .notificationNameLength, .notificationNameRead, .notificationNameEncoding: [:]
            case .system(let error as any Error), .notify(let error as any Error): [NSUnderlyingErrorKey: error]
        }
    }
}
