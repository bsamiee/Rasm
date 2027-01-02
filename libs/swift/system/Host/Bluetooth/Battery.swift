internal import CasePathsCore
internal import CoreBluetooth
public import Encoding
public import Foundation

// --- [TYPES] ---------------------------------------------------------------------------

extension BluetoothPeripheral {
    public struct Battery: Hashable, Identifiable, Sendable {
        public enum ID: Codable, Comparable, Hashable, Sendable {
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

        var charge: (percentage: UInt8, observedAt: Date)? {
            let reported = status?.success
            let power = reported.flatMap { status in status.percentage.map { (percentage: $0, observedAt: status.observedAt) } }
            let level = percentage.success.map { (percentage: $0, observedAt: observedAt) }
            return reported?.isPresent == false ? nil : [power, level].compactMap(\.self).max { earlier, later in earlier.observedAt < later.observedAt }
        }

        var issues: [HostError] {
            let subscriptions = [notifications?.failure, statusNotifications?.failure].compactMap(\.self).filter { failure in !failure.is(\.unsupported) }
            let level = status?.success?.isPresent == false ? nil : percentage.failure
            return subscriptions + [presentation?.failure, status?.failure, level].compactMap(\.self)
        }
    }
}

final class BatteryService {
    private enum Descriptor {
        case pending
        case discovering
        case reading(CBDescriptor)
        case complete(Result<BluetoothPeripheral.Battery.PresentationFormat, HostError>?)

        var isComplete: Bool {
            switch self {
            case .complete: true
            case .pending, .discovering, .reading: false
            }
        }

        func presentation(missing failure: HostError? = nil) -> Result<BluetoothPeripheral.Battery.PresentationFormat, HostError>? {
            switch self {
            case .complete(let result): result
            case .pending, .discovering, .reading: failure.map(Result.failure)
            }
        }

        mutating func discover(_ source: CBCharacteristic?) -> [(CBPeripheral) -> Void] {
            switch (self, source) {
            case (.pending, let source?):
                self = .discovering
                return [{ $0.discoverDescriptors(for: source) }]
            case (.pending, nil), (.discovering, _), (.reading, _), (.complete, _): return []
            }
        }

        mutating func found(_ result: Result<CBDescriptor?, HostError>) -> (read: ((CBPeripheral) -> Void)?, changed: Bool) {
            switch (self, result) {
            case (.discovering, .success(let format?)):
                self = .reading(format)
                return ({ $0.readValue(for: format) }, false)
            case (.discovering, .success(nil)): self = .complete(nil)
            case (.discovering, .failure(let failure)): self = .complete(.failure(failure))
            case (.pending, _), (.reading, _), (.complete, _): return (nil, false)
            }
            return (nil, true)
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

        mutating func request(_ observing: Bool, for source: CBCharacteristic, query: HostQuery) -> [(CBPeripheral) -> Void] {
            switch self {
            case .enabled(true) where !observing && source.isNotifying:
                self = .changing(false)
                return [{ $0.setNotifyValue(false, for: source) }]
            case .idle where source.isNotifying: self = .enabled(owned: false)
            case .idle where observing && source.properties.isDisjoint(with: [.notify, .indicate]): self = .refused(.unsupported(query))
            case .idle where observing:
                self = .changing(true)
                return [{ $0.setNotifyValue(true, for: source) }]
            case .refused where !observing: self = .idle
            case .idle, .changing, .enabled, .refused: return []
            }
            return []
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

        mutating func update(requests: [UUID: BatteryConnection.Request], polling: Bool) -> [(CBPeripheral) -> Void] {
            switch (source, subscription) {
            case (nil, _), (_, .changing): return []
            case (let source?, _):
                let readers = Set(
                    requests.values.filter { request in
                        let refresh = polling && request.state == .observing && (!isNotifying || latest?.value.failure != nil)
                        return sample(for: request) == nil || refresh
                    }.map(\.id))
                let commands: [(CBPeripheral) -> Void]
                switch reading {
                case let pending? where !pending.isEmpty:
                    reading = pending.union(readers)
                    commands = []
                case nil where source.properties.contains(.read) && !readers.isEmpty:
                    reading = readers
                    commands = [{ $0.readValue(for: source) }]
                case .some, nil: commands = []
                }
                return commands + subscription.request(requests.values.contains(where: \.wantsNotifications), for: source, query: query)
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

    var hasPresentation: Bool { descriptor.isComplete }

    var presentationID: BluetoothPeripheral.Battery.ID? {
        descriptor.presentation()?.success.flatMap { format in
            format.namespace == 1 && format.description != 0 ? .presentation(peripheral: peripheral, namespace: format.namespace, description: format.description) : nil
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
        let found = attribute(CBUUID(string: CBUUIDCharacteristicFormatString), in: level?.source?.descriptors, error: error)
        let result = descriptor.found(found)
        result.read?(device)
        return result.changed
    }

    func received(_ format: CBDescriptor, error: (any Error)?) -> Bool {
        descriptor = .complete(result(error) { () throws(HostError) in try BluetoothPeripheral.Battery.PresentationFormat(format, query: query) })
        return true
    }

    // --- [DELIVERY] --------------------------------------------------------------------

    func update(on device: CBPeripheral, requests: [UUID: BatteryConnection.Request], polling: Bool = false) {
        let reads = (level?.update(requests: requests, polling: polling) ?? []) + (status?.update(requests: requests, polling: polling) ?? [])
        let commands = reads + descriptor.discover(level?.source)
        commands.forEach { $0(device) }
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
        let presentation = descriptor.presentation(missing: missing)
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

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Collection<BluetoothPeripheral.Battery> {
    var batteries: [BatteryLevel] {
        let parts = map { BatteryLevel.Part($0.position ?? $0.status?.success?.position, isOnly: count == 1) }
        let counts = Dictionary(grouping: parts, by: \.self)
        return zip(self, parts).compactMap { battery, part in
            let status = battery.status?.success
            let unique = part.flatMap { counts[$0]?.count == 1 ? $0 : nil }
            return battery.charge.flatMap { charge in
                BatteryLevel(
                    part: unique ?? .service(battery.id), level: Double(charge.percentage), isCharging: status?.isCharging, observedAt: charge.observedAt, status: .init(reportedLevel: status?.level))
            }
        }
    }
}

extension BatteryLevel.Part {
    init?(_ position: OpenEnum<BluetoothPeripheral.Battery.Position>?, isOnly: Bool) {
        switch position {
        case .known(.left)?: self = .left
        case .known(.right)?: self = .right
        case let position?: self = .position(position.rawValue)
        case nil where isOnly: self = .single
        case nil: return nil
        }
    }
}
