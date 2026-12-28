public import CasePaths
public import CoreFoundation
internal import Darwin
public import Encoding
public import Processes
public import System

// --- [TYPES] ---------------------------------------------------------------------------

@CaseDescription public enum HostQuery: Hashable, Sendable {
    case audioOutput
    case audioProcesses
    case batteryPower
    case sysctl(String)
    case loadAdvisory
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

@CasePathable @DomainError public enum HostError: Hashable {
    case absent(HostQuery)
    case audio(HostQuery, AudioStatus)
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

// --- [OPERATIONS] ----------------------------------------------------------------------

extension HostQuery {
    func require<Value>(_ answer: Value?) throws(HostError) -> Value {
        switch answer {
        case let value?: value
        case nil: throw .absent(self)
        }
    }

    func decode<Value>(_ answer: Any?) throws(HostError) -> Value {
        let answer = try require(answer)
        return switch answer as? Value {
        case let value?: value
        case nil: throw .mistyped(self, CFGetTypeID(answer as CFTypeRef))
        }
    }

    func check(_ status: kern_return_t) throws(HostError) {
        switch status {
        case KERN_SUCCESS: ()
        case let failure: throw .mach(self, MachStatus(failure))
        }
    }

    func check(size: Int, expected: Int) throws(HostError) {
        switch size {
        case expected: ()
        case let read: throw .size(self, expected: expected, read: read)
        }
    }
}
