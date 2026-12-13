public import CasePaths
public import Encoding
public import Foundation
public import System
public import Processes

// --- [ERRORS] --------------------------------------------------------------------------

@ErrorStorage public struct HostError: DomainError {
    @CasePathable @ErrorReason public enum Reason {
        case absent
        case unsupported
        case size(expected: Int, read: Int)
        case malformed(String)
        case system(Errno)
        case mach(MachStatus)
        case notify(NotifyStatus)
        case readBack(UInt64)
        case reserved(uid_t)
    }
}
