public import CasePaths
public import CoreFoundation
public import Encoding
public import Processes
public import System

// --- [TYPES] ---------------------------------------------------------------------------

public enum HostQuery: Hashable, Sendable, ErrorFactFormattable {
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

    public func formattedFact() -> String? {
        switch self {
        case .sysctl(let name): "sysctl \(name)"
        case .mib(let numbers): "mib \(numbers.map(String.init).joined(separator: "."))"
        case .loadAverage: "loadAverage"
        case .processorLoad: "processorLoad"
        case .vmStatistics: "vmStatistics"
        case .hostUUID: "hostUUID"
        case .uname: "uname"
        case .powerSources: "powerSources"
        case .powerSourceList: "powerSourceList"
        case .powerSourceDescription: "powerSourceDescription"
        case .powerSourceField(let field): "powerSourceField \(field)"
        case .timeRemaining: "timeRemaining"
        case .providingSource: "providingSource"
        case .assertion(let reason): "assertion \(reason)"
        case .assertionsStatus: "assertionsStatus"
        case .assertionsByProcess: "assertionsByProcess"
        case .powerManagement: "powerManagement"
        case .sleepSystem: "sleepSystem"
        case .systemPowerRegistration: "systemPowerRegistration"
        case .allowPowerChange: "allowPowerChange"
        case .cancelPowerChange: "cancelPowerChange"
        case .notification(let name): "notification \(name)"
        case .process(let pid): "process \(pid)"
        }
    }
}

// --- [ERRORS] --------------------------------------------------------------------------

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
