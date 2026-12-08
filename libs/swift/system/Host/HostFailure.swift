package import CasePaths
package import CoreGraphics
package import Encoding
import Foundation
package import Processes
package import System

// --- [ERRORS] --------------------------------------------------------------------------

package struct HostFailure: ModuleError, Equatable {
    @CasePathable
    package enum Reason: Equatable, Sendable {
        case absent
        case size(expected: Int, read: Int)
        case malformed(String)
        case system(Errno)
        case mach(ProcessFailure.Status)
        case graphics(CGError)
        case notify(DarwinNotification.Failure)
    }

    package let subject: String
    package let reason: Reason

    package init(subject: String, reason: Reason) {
        (self.subject, self.reason) = (subject, reason)
    }

    package var errorUserInfo: [String: Any] {
        switch reason {
            case .system(let error as any Error), .notify(let error as any Error): [NSUnderlyingErrorKey: error]
            case .graphics(let status): [NSUnderlyingErrorKey: status.error]
            case .absent, .size, .malformed, .mach: [:]
        }
    }
}
