package import CasePaths
package import Errors
package import Foundation
package import System

// --- [ERRORS] --------------------------------------------------------------------------

@CasePathable @ErrorReason package enum HostReason {
    case absent
    case size(expected: Int, read: Int)
    case malformed(String)
    case system(Errno)
    case mach(MachStatus)
    case notify(NotifyStatus)
    case readBack(UInt64)
    case reserved(uid_t)
}
