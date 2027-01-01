internal import CoreBluetooth
public import Encoding
public import Foundation

// --- [TYPES] ---------------------------------------------------------------------------

extension BluetoothPeripheral {
    public struct Battery: Hashable, Identifiable, Sendable {
        public enum ID: Hashable, Sendable {
            case presentation(peripheral: UUID, namespace: UInt8, description: UInt16)
            case service(UUID)
        }

        public struct PresentationFormat: Hashable, Sendable {
            public let format: UInt8
            public let exponent: Int8
            public let unit: UInt16
            public let namespace: UInt8
            public let description: UInt16

            init(_ descriptor: CBDescriptor, query: HostQuery) throws(HostError) {
                let data: Data = try query.decode(descriptor.value)
                try query.check(size: data.count, expected: 7)
                let bytes = data.bytes
                format = bytes.load(fromByteOffset: 0, as: UInt8.self)
                exponent = bytes.load(fromByteOffset: 1, as: Int8.self)
                unit = bytes.load(fromByteOffset: 2, as: UInt16.self, .littleEndian)
                namespace = bytes.load(fromByteOffset: 4, as: UInt8.self)
                description = bytes.load(fromByteOffset: 5, as: UInt16.self, .littleEndian)
            }
        }

        public let id: ID
        public let instance: Int
        public let percentage: Result<UInt8, HostError>
        public let observedAt: Date
        public let position: OpenEnum<Position>?
        public let presentation: Result<PresentationFormat, HostError>?
        public let notifications: Result<Bool, HostError>?
        public let status: Result<Status, HostError>?
        public let statusNotifications: Result<Bool, HostError>?
    }
}

final class BatteryService {
    private enum Descriptor {
        case pending
        case discovering
        case reading(CBDescriptor)
        case complete(Result<BluetoothPeripheral.Battery.PresentationFormat, HostError>?)

        init(_ result: Result<CBDescriptor?, HostError>) {
            self =
                switch result {
                case .failure(let failure): .complete(.failure(failure))
                case .success(nil): .complete(nil)
                case .success(let format?): .reading(format)
                }
        }
    }

    private enum Subscription: Sendable {
        case idle
        case changing(Bool)
        case enabled(owned: Bool)
        case refused(HostError?)

        var result: Result<Bool, HostError>? {
            switch self {
            case .idle, .changing: nil
            case .enabled: .success(true)
            case .refused(let failure): failure.map(Result.failure) ?? .success(false)
            }
        }

        func requested(_ observing: Bool, for source: CBCharacteristic, query: HostQuery) -> Self {
            switch self {
            case .enabled(true) where !observing && source.isNotifying: .changing(false)
            case .idle where source.isNotifying: .enabled(owned: false)
            case .idle where observing && source.properties.isDisjoint(with: [.notify, .indicate]): .refused(.unsupported(query))
            case .idle where observing: .changing(true)
            case .refused where !observing: .idle
            default: self
            }
        }

        func reported(_ notifying: Bool, failure: HostError?) -> Self {
            switch self {
            case .idle, .refused: self
            case .enabled where notifying && failure == nil: self
            case .changing(false) where !notifying: .idle
            case .changing(true) where notifying && failure == nil: .enabled(owned: true)
            default: .refused(failure)
            }
        }
    }

    private struct Characteristic<Value: Sendable> {
        struct Sample: Sendable {
            let value: Result<Value, HostError>
            let observedAt: Date
        }

        let source: CBCharacteristic?
        let query: HostQuery
        private var subscription = Subscription.idle
        private var reading: Set<UUID>?
        private var replies: [UUID: Sample] = [:]
        private var latest: Sample?

        init?(_ match: Result<CBCharacteristic?, HostError>, query: HostQuery, required: Bool = false) {
            self.query = query
            switch match {
            case .success(nil) where !required: return nil
            case .success(let source?):
                self.source = source
                latest = source.properties.contains(.read) ? nil : Sample(value: .failure(.unsupported(query)), observedAt: .now)
            default:
                source = nil
                latest = Sample(value: .failure(match.failure ?? .absent(query)), observedAt: .now)
            }
        }

        var isNotifying: Bool { subscription.result?.success == true }
        var awaitingSubscription: Bool { source != nil && subscription.result == nil }

        func notifications(for request: BatteryConnection.Request, missing: HostError?) -> Result<Bool, HostError>? {
            request.wantsNotifications && source != nil ? subscription.result ?? missing.map(Result.failure) : nil
        }

        func sample(for request: BatteryConnection.Request) -> Sample? {
            switch source {
            case nil: latest
            case let source? where !source.properties.contains(.read) && !request.wantsNotifications: Sample(value: .failure(.unsupported(query)), observedAt: .now)
            default: request.wantsNotifications ? latest : replies[request.id]
            }
        }

        func isReady(for request: BatteryConnection.Request) -> Bool { sample(for: request) != nil && (!request.wantsNotifications || !awaitingSubscription) }

        mutating func withdraw(_ id: UUID) {
            replies[id] = nil
            reading?.remove(id)
        }

        mutating func update(on device: CBPeripheral, requests: [UUID: BatteryConnection.Request]) {
            switch (source, subscription) {
            case (nil, _), (_, .changing): return
            case (let source?, _):
                let readers = Set(requests.values.compactMap { sample(for: $0) == nil ? $0.id : nil })
                switch reading {
                case let pending? where !pending.isEmpty: reading?.formUnion(readers)
                case nil where source.properties.contains(.read) && !readers.isEmpty:
                    reading = readers
                    device.readValue(for: source)
                default: break
                }
                subscription = subscription.requested(requests.values.contains(where: \.wantsNotifications), for: source, query: query)
                switch subscription {
                case .changing(let enabled): device.setNotifyValue(enabled, for: source)
                default: break
                }
            }
        }

        mutating func notificationChanged(_ source: CBCharacteristic, error: (any Error)?) -> Bool {
            let next = subscription.reported(source.isNotifying, failure: error.map { .foundation(query, $0 as NSError) })
            return exchange(&subscription, with: next).result != next.result
        }

        mutating func received(_ source: CBCharacteristic, error: (any Error)?, requests: [UUID: BatteryConnection.Request], decode: (Data, HostQuery, Date) throws(HostError) -> Value) -> Bool {
            let waiting = reading.take()
            switch waiting {
            case let clients? where clients.isEmpty: return false
            case nil where !isNotifying && !source.isNotifying: return false
            default: break
            }
            let observedAt = Date.now
            let reading: Result<Value, HostError> =
                switch error {
                case let error?: .failure(.foundation(query, error as NSError))
                case nil: Result { () throws(HostError) in try decode(query.require(source.value), query, observedAt) }
                }
            let sample = Sample(value: reading, observedAt: observedAt)
            latest = sample
            let recipients = requests.compactMapValues { $0.state == .reading && waiting?.contains($0.id) == true ? sample : nil }
            replies.merge(recipients) { first, _ in first }
            return true
        }
    }

    private static var levelID: CBUUID { CBUUID(string: "2A19") }
    private static var statusID: CBUUID { CBUUID(string: "2BED") }
    static var characteristics: [CBUUID] { [levelID, statusID] }

    let service: CBService
    let instance: Int
    private let peripheral: UUID
    private let discovered = ContinuousClock.now
    private var identity: BluetoothPeripheral.Battery.ID?
    private var level: Characteristic<UInt8>?
    private var status: Characteristic<BluetoothPeripheral.Battery.Status>?
    private var descriptor = Descriptor.pending

    init(_ service: CBService, instance: Int, peripheral: UUID) {
        self.service = service
        self.instance = instance
        self.peripheral = peripheral
    }

    private var query: HostQuery { .bluetoothBattery(peripheral, instance) }

    var hasPresentation: Bool {
        switch descriptor {
        case .complete: true
        default: false
        }
    }

    var presentationID: BluetoothPeripheral.Battery.ID? {
        switch descriptor {
        case .complete(.success(let format)?) where format.namespace == 1 && format.description != 0:
            .presentation(peripheral: peripheral, namespace: format.namespace, description: format.description)
        default: nil
        }
    }

    var isNotifying: Bool { level?.isNotifying == true || status?.isNotifying == true }
    var awaitingSubscription: Bool { level?.awaitingSubscription != false || status?.awaitingSubscription == true }

    func owns(_ attribute: CBAttribute) -> Bool {
        switch descriptor {
        case .reading(let format) where format === attribute: true
        default: level?.source === attribute || status?.source === attribute || (service === attribute && level == nil)
        }
    }

    private func result<Value>(_ error: (any Error)?, _ decode: () throws(HostError) -> Value) -> Result<Value, HostError> {
        switch error {
        case let error?: .failure(.foundation(query, error as NSError))
        case nil: Result(catching: decode)
        }
    }

    private func attribute<Value: CBAttribute>(_ uuid: CBUUID, in attributes: [Value]?, error: (any Error)?) -> Result<Value?, HostError> {
        result(error) { () throws(HostError) in
            let matches = attributes?.filter { $0.uuid == uuid } ?? []
            try HostError.require(matches.count <= 1, .size(query, expected: 1, read: matches.count))
            return matches.first
        }
    }

    func discover(error: (any Error)?) -> Bool {
        level = Characteristic(attribute(Self.levelID, in: service.characteristics, error: error), query: query, required: true)
        status = Characteristic(attribute(Self.statusID, in: service.characteristics, error: error), query: query)
        descriptor = level?.source == nil ? .complete(nil) : .pending
        return hasPresentation
    }

    func discoverFormat(on device: CBPeripheral, error: (any Error)?) -> Bool {
        switch descriptor {
        case .discovering: descriptor = Descriptor(attribute(CBUUID(string: CBUUIDCharacteristicFormatString), in: level?.source?.descriptors, error: error))
        default: return false
        }
        switch descriptor {
        case .reading(let format):
            device.readValue(for: format)
            return false
        default: return true
        }
    }

    func received(_ format: CBDescriptor, error: (any Error)?) -> Bool {
        descriptor = .complete(result(error) { () throws(HostError) in try BluetoothPeripheral.Battery.PresentationFormat(format, query: query) })
        return true
    }

    // --- [DELIVERY] --------------------------------------------------------------------

    func update(on device: CBPeripheral, requests: [UUID: BatteryConnection.Request]) {
        level?.update(on: device, requests: requests)
        status?.update(on: device, requests: requests)
        switch (descriptor, level?.source) {
        case (.pending, let source?):
            descriptor = .discovering
            device.discoverDescriptors(for: source)
        default: break
        }
    }

    func withdraw(_ id: UUID) {
        level?.withdraw(id)
        status?.withdraw(id)
    }

    func received(_ characteristic: CBCharacteristic, error: (any Error)?, requests: [UUID: BatteryConnection.Request]) -> Bool {
        switch characteristic {
        case _ where level?.source === characteristic:
            level?.received(characteristic, error: error, requests: requests) { data, query, _ throws(HostError) in
                try query.check(size: data.count, expected: MemoryLayout<UInt8>.size)
                return try BluetoothPeripheral.Battery.percentage(data.bytes[0], query: query)
            } ?? false
        case _ where status?.source === characteristic:
            status?.received(characteristic, error: error, requests: requests) { data, query, observedAt throws(HostError) in
                try BluetoothPeripheral.Battery.Status(data, observedAt: observedAt, query: query)
            } ?? false
        default: false
        }
    }

    func notificationChanged(_ characteristic: CBCharacteristic, error: (any Error)?) -> Bool {
        level?.source === characteristic ? level?.notificationChanged(characteristic, error: error) ?? false : status?.notificationChanged(characteristic, error: error) ?? false
    }

    func isReady(for request: BatteryConnection.Request) -> Bool { hasPresentation && level?.isReady(for: request) == true && status?.isReady(for: request) != false }

    func battery(for request: BatteryConnection.Request, identities: [BluetoothPeripheral.Battery.ID: Int], interruptedBy failure: HostError?) -> BluetoothPeripheral.Battery {
        let missing = failure ?? (discovered <= request.deadline && request.deadline <= .now ? HostError.timedOut(query) : nil)
        let reading = level?.sample(for: request)
        let power: Result<BluetoothPeripheral.Battery.Status, HostError>? = status?.sample(for: request)?.value ?? (status == nil ? nil : missing.map(Result.failure))
        let presentation: Result<BluetoothPeripheral.Battery.PresentationFormat, HostError>? =
            switch descriptor {
            case .complete(let format): format
            default: missing.map(Result.failure)
            }
        let recognized = presentationID.flatMap { identities[$0] == 1 ? $0 : nil }
        let id = identity ?? recognized ?? .service(UUID())
        identity = id
        let position: OpenEnum<BluetoothPeripheral.Battery.Position>? =
            switch recognized {
            case .presentation(_, _, let description): OpenEnum(rawValue: description)
            default: nil
            }
        let percentage: Result<UInt8, HostError> = power?.success?.isPresent == false ? .failure(.absent(query)) : reading?.value ?? .failure(missing ?? .absent(query))
        return BluetoothPeripheral.Battery(
            id: id, instance: instance, percentage: percentage, observedAt: reading?.observedAt ?? .now, position: position, presentation: presentation,
            notifications: level?.notifications(for: request, missing: missing), status: power, statusNotifications: status?.notifications(for: request, missing: missing))
    }
}
