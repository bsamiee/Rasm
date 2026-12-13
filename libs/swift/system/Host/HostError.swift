public import CasePaths
public import CoreFoundation
public import Encoding
internal import Foundation
public import System
public import Processes

// --- [TYPES] ---------------------------------------------------------------------------

public enum HostQuery: Hashable, Sendable {
    case sysctl(String)
    case mib([Int32])
    case loadAverage
    case processorLoad
    case vmStatistics
    case hostUUID
    case uname
    case powerSources
    case powerSourceList
    case powerSourceDescription
    case powerSourceField(String)
    case timeRemaining
    case providingSource
    case assertion(String)
    case assertionsStatus
    case assertionsByProcess
    case powerManagement
    case sleepSystem
    case systemPowerRegistration
    case allowPowerChange
    case cancelPowerChange
    case notification(String)
    case process(pid_t)
}

// --- [ERRORS] --------------------------------------------------------------------------

@ErrorStorage public struct HostError: DomainError {
    @CasePathable @ErrorReason public enum Reason {
        case absent(HostQuery)
        case unsupported(HostQuery)
        case size(HostQuery, expected: Int, read: Int)
        case mistyped(HostQuery, CFTypeID)
        case unrecognized(HostQuery, String)
        case outOfRange(HostQuery, Double)
        case system(HostQuery, Errno)
        case mach(HostQuery, MachStatus)
        case notify(HostQuery, NotifyStatus)
        case readBack(HostQuery, UInt64)
        case reserved(HostQuery, uid_t)
    }
}
