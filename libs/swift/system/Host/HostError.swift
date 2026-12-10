package import CasePaths
package import Errors
package import Foundation
package import System

// --- [ERRORS] --------------------------------------------------------------------------

package struct HostError: ModuleError, Equatable {
    @CasePathable
    @ErrorReason
    package enum Reason {
        case absent
        case size(expected: Int, read: Int)
        case malformed(String)
        case system(Errno)
        case mach(MachStatus)
        case notify(NotifyStatus)
        case readBack(UInt64)
        case reserved(uid_t)
    }

    package let subject: String
    package let reason: Reason

    package init(subject: String, reason: Reason) {
        (self.subject, self.reason) = (subject, reason)
    }
}
