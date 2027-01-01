public import CasePaths
public import Concurrency
public import CoreAudio
public import CoreBluetooth
public import CoreFoundation
internal import Darwin
public import Encoding
public import Foundation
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
    case bluetoothBattery(UUID, Int)
    case bluetoothDevice(String)
    case bluetoothPeripheral(UUID)
    case hostUUID
    case mobileBattery(String)
    case mobileDevice(String)
    case mobileDevices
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
    struct Fields {
        let values: [String: Any]
        let query: (String) -> HostQuery
        var issues: [HostError] = []

        mutating func count(_ key: String) -> Int? { read(key) { (value: Int) in value >= 0 ? value : nil } }
        mutating func percentage(_ key: String) -> Double? { read(key) { (value: Double) in (0...100).contains(value) ? value : nil } }

        mutating func collect<Value>(_ read: () throws(HostError) -> Value) -> Value? {
            do throws(HostError) { return try read() } catch {
                issues.append(error)
                return nil
            }
        }

        mutating func read<Raw, Value>(_ key: String, as convert: (Raw) -> Value?) -> Value? {
            values[key].flatMap { value in
                let query = query(key)
                return collect { () throws(HostError) in
                    let raw: Raw = try query.decode(value)
                    return try HostError.require(convert(raw), or: .unrecognized(query, "\(raw)"))
                }
            }
        }

        mutating func elements<Raw, Value>(_ key: String, _ transform: (Raw) throws(HostError) -> Value) -> [Value]? {
            let query = self.query(key)
            let elements: [Any]? = read(key)
            return elements?.compactMap { value in collect { () throws(HostError) in try transform(query.decode(value)) } }
        }

        mutating func measurement<Unit: Dimension>(_ key: String, unit: Unit) -> Measurement<Unit>? { read(key) { (value: Int32) in Measurement(value: Double(value), unit: unit) } }

        mutating func read<Value>(_ key: String, name: (String) -> Value, code: (Int) -> Value) -> Value? {
            read(key) { (value: Any) in decodedProperty(value, as: String.self).map(name) ?? decodedProperty(value, as: Int.self).map(code) }
        }

        mutating func identifier<Value: RawRepresentable & SendableMetatype>(_ key: String) -> OpenEnum<Value>? where Value.RawValue == String {
            let value = read(key, as: OpenEnum<Value>.init(rawValue:))
            switch value {
            case .unknown(let raw)?: issues.append(.unrecognized(query(key), raw))
            default: break
            }
            return value
        }

        mutating func read<Value>(_ key: String) -> Value? { read(key) { (value: Value) in value } }
    }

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
    case bluetoothRemovalFailed(address: String)
    case bluetoothUnavailable(CBManagerState)
    case foundation(HostQuery, NSError)
    case mobile(HostQuery, Int32)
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
    indirect case unconfirmedBluetoothRemoval(address: String, cause: HostError)
    indirect case selection(route: AudioDevice.Route, uid: String, submitted: Bool, last: Result<String?, HostError>?, cause: HostError)
    indirect case partialAudio(uid: String, applied: [AudioDevice.Change], cause: HostError)
    indirect case unconfirmedAudio(property: HostQuery, attempted: AudioDevice.Change, readBack: Result<AudioDevice.Change, HostError>, cause: HostError)
    case aggregate([HostError])
}
