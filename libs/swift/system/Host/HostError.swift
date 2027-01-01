public import CasePaths
public import Concurrency
public import CoreAudio
public import CoreFoundation
internal import Darwin
public import Encoding
public import Processes
public import System

// --- [TYPES] ---------------------------------------------------------------------------

@CaseDescription public enum HostQuery: Hashable, Sendable {
    case accessoryPowerSources
    case advisoryField(String)
    case audioDevices
    case audioOutput
    case audioProcesses
    case audioProperty(uid: String, objectID: UInt32, address: AudioObjectPropertyAddress)
    case audioRoute(AudioDevice.Route)
    case batteryPower
    case bluetooth
    case bluetoothDevice(String)
    case hostUUID
    case notification(String)
    case powerManagement
    case powerSource(String)
    case powerSources
    case process(pid_t)
    case registry(String)
    case sleepAssertion(String)
    case sysctl(String)
    case systemLoad
    case vmStatistics
}

extension HostQuery {
    func require<Value: ~Copyable>(_ answer: consuming Value?) throws(HostError) -> Value { try HostError.require(answer, or: .absent(self)) }

    func decode<Value>(_ answer: Any?) throws(HostError) -> Value {
        let answer = try require(answer)
        return try HostError.require(decodedProperty(answer, as: Value.self), or: .mistyped(self, CFGetTypeID(answer as CFTypeRef)))
    }

    func check(_ status: kern_return_t) throws(HostError) { try HostError.require(status == KERN_SUCCESS, .mach(self, MachStatus(status))) }
    func check(size: Int, expected: Int) throws(HostError) { try HostError.require(size == expected, .size(self, expected: expected, read: size)) }
}

@CasePathable @DomainError public enum HostError: AggregateError, CancellableError, Hashable {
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
    case superseded(HostQuery)
    case timedOut(HostQuery)
    case cancelled
    indirect case bluetoothLink(address: String, requested: Bool, status: MachStatus, readBack: Result<BluetoothDevice, HostError>)
    indirect case selection(route: AudioDevice.Route, uid: String, submitted: Bool, last: Result<String?, HostError>?, cause: HostError)
    indirect case partialAudio(uid: String, applied: [AudioDevice.Change], cause: HostError)
    indirect case unconfirmedAudio(property: HostQuery, attempted: AudioDevice.Change, readBack: Result<AudioDevice.Change, HostError>, cause: HostError)
    case aggregate([HostError])
}
