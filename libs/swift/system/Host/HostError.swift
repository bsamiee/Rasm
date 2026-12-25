public import CasePaths
public import CoreFoundation
public import Encoding
public import Processes
public import System

// --- [TYPES] ---------------------------------------------------------------------------

public enum HostQuery: Hashable, Sendable {
    case sysctl(String)
    case loadAverage
    case processorLoad
    case vmStatistics
    case hostUUID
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

@DomainError public struct HostError: Equatable, Hashable {
    @CasePathable public enum Reason: Equatable, Hashable {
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

extension HostError { static func system(_ query: HostQuery) -> (Errno) -> Reason { { code in .system(query, code) } } }
