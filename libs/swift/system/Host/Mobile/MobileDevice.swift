internal import AsyncAlgorithms
public import Encoding
public import Foundation
internal import MacOSSPI

// --- [TYPES] ---------------------------------------------------------------------------

public struct MobileDevice: Hashable, Identifiable, Sendable {
    public enum DeviceClass: String, Hashable, Sendable {
        case phone = "iPhone"
        case tablet = "iPad"
        case watch = "Watch"
        case mediaPlayer = "iPod"
        case television = "AppleTV"
        case headset = "RealityDevice"
    }

    public enum Interface: Hashable, Sendable {
        case usb
        case network
        case companion
        case direct
        case unknown(Int32)

        init(_ value: AMDeviceInterface) {
            self =
                switch value {
                case .usb: .usb
                case .network: .network
                case .companion: .companion
                case .direct: .direct
                default: .unknown(value.rawValue)
                }
        }
    }

    public struct Battery: Hashable, Sendable {
        public let percentage: UInt8?
        public let isCharging: Bool?
        public let isFullyCharged: Bool?
        public let isExternallyPowered: Bool?
        public let isChargeCapable: Bool?
        public let observedAt: Date

        init(_ domain: [String: Any], query: HostQuery, observedAt: Date) throws(HostError) {
            percentage = try domain["BatteryCurrentCapacity"].map { value throws(HostError) in
                let percent: Double = try query.decode(value)
                return try HostError.require(percent <= 100 ? UInt8(exactly: percent) : nil, or: .outOfRange(query, percent))
            }
            isCharging = try domain["BatteryIsCharging"].map(query.decode)
            isFullyCharged = try domain["FullyCharged"].map(query.decode)
            isExternallyPowered = try domain["ExternalConnected"].map(query.decode)
            isChargeCapable = try domain["ExternalChargeCapable"].map(query.decode)
            self.observedAt = observedAt
        }
    }

    struct Identity: Hashable, Sendable {
        let name: String?
        let deviceClass: OpenEnum<DeviceClass>?
        let bluetoothAddress: BluetoothDevice.Address?
        let issues: [HostError]

        init(_ values: [String: Any], query: HostQuery) {
            var fields = HostQuery.Fields(values: values, query: { _ in query })
            name = fields.read("DeviceName")
            deviceClass = fields.read("DeviceClass", as: OpenEnum<DeviceClass>.init(rawValue:))
            bluetoothAddress = fields.read("BluetoothAddress", as: BluetoothDevice.Address.init(_:))
            issues = fields.issues
        }
    }

    struct Attachment: Hashable, Sendable {
        let id = UUID().uuidString
        weak let connection: MobileConnection?

        static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id }
        func hash(into hasher: inout Hasher) { hasher.combine(id) }
    }

    let attachment: Attachment
    public let udid: String
    public let interface: Interface
    public internal(set) var pairedCompanionUDID: String?
    public internal(set) var pairedWatchUDID: String?
    var identity: Identity?

    public var id: String { attachment.id }
    public var name: String? { identity?.name }
    public var deviceClass: OpenEnum<DeviceClass>? { identity?.deviceClass }
    public var bluetoothAddress: BluetoothDevice.Address? { identity?.bluetoothAddress }
    public var identityIssues: [HostError] { identity?.issues ?? [] }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension MobileDevice {
    public static func changes() -> some AsyncSequence<Result<[Self], HostError>, Never> & Sendable { CollectionOfOne(()).async.flatMap { _ in await MobileDiscovery.shared.value.observe() } }

    public func identified(until deadline: ContinuousClock.Instant) async throws(HostError) -> Self {
        try await read(.mobileDevice(id), until: deadline) { request async throws(HostError) in
            try await request.perform { connection async throws(HostError) in try await connection.identify(request) }
        }
    }

    public func battery(until deadline: ContinuousClock.Instant) async throws(HostError) -> Battery {
        try await read(.mobileBattery(id), until: deadline) { request async throws(HostError) in try await request.perform { connection async throws(HostError) in try connection.battery(request) } }
    }

    public func companionIdentifiers(until deadline: ContinuousClock.Instant) async throws(HostError) -> [String] {
        try await read(.mobileDevice(id), until: deadline) { request async throws(HostError) in try await request.service(.companions).companionIdentifiers() }
    }

    public func withHeartbeat<Value: Sendable>(until deadline: ContinuousClock.Instant, _ operation: @escaping @Sendable () async throws(HostError) -> Value) async throws(HostError) -> Value {
        try await read(.mobileDevice(id), until: deadline) { request async throws(HostError) in try await request.service(.heartbeat).run(during: operation) }
    }
}
