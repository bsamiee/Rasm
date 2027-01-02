internal import AsyncAlgorithms
private import Concurrency
public import Encoding
public import Foundation
private import IOKit.pwr_mgt
internal import MacOSSPI

// --- [TYPES] ---------------------------------------------------------------------------

public struct MobileDevice: Hashable, Identifiable, Sendable {
    public enum Change: Sendable {
        case attached(MobileDevice)
        case updated(MobileDevice)
        case detached(String)
    }

    public enum DeviceClass: String, Hashable, Sendable {
        case phone = "iPhone"
        case tablet = "iPad"
        case watch = "Watch"
        case mediaPlayer = "iPod"
        case television = "AppleTV"
        case headset = "RealityDevice"
    }

    public struct Power: Hashable, Sendable {
        public let battery: BatteryLevel?
        public let isFullyCharged: Bool?
        public let isExternallyPowered: Bool?
        public let isChargeCapable: Bool?
        public let observedAt: Date

        init(_ domain: [String: Any], query: HostQuery, observedAt: Date) throws(HostError) {
            let isCharging: Bool? = try domain["BatteryIsCharging"].map(query.decode)
            isFullyCharged = try domain[kIOPMFullyChargedKey].map(query.decode)
            isExternallyPowered = try domain[kIOPMPSExternalConnectedKey].map(query.decode)
            isChargeCapable = try domain[kIOPMPSExternalChargeCapableKey].map(query.decode)
            let status = BatteryLevel.Status(isCharged: isFullyCharged, isExternallyPowered: isExternallyPowered, isChargeCapable: isChargeCapable)
            battery = try domain["BatteryCurrentCapacity"].map { value throws(HostError) in
                let percent: Double = try query.decode(value)
                return try HostError.require(BatteryLevel(part: .single, level: percent, isCharging: isCharging, observedAt: observedAt, status: status), or: .outOfRange(query, percent))
            }
            self.observedAt = observedAt
        }
    }

    struct Identity: Hashable, Sendable {
        let name: String?
        let deviceClass: OpenEnum<DeviceClass>?
        let modelCode: String?
        let bluetoothAddress: BluetoothDevice.Address?
        let issues: [HostError]

        init(_ values: [String: Any], query: HostQuery) {
            var fields = HostQuery.Fields(values: values, query: { _ in query })
            name = fields.read("DeviceName")
            deviceClass = fields.read("DeviceClass", as: OpenEnum<DeviceClass>.init(rawValue:))
            modelCode = fields.read("ProductType")
            bluetoothAddress = fields.read("BluetoothAddress", as: BluetoothDevice.Address.init(_:))
            issues = fields.issues
        }
    }

    struct Attachment: Hashable, Sendable {
        let id = UUID().uuidString
        weak let connection: MobileConnection?
        let udid: String
        let interface: Accessory.Transport
        var pairedCompanionUDID: String?
        var pairedWatchUDID: String?

        static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id && lhs.pairedCompanionUDID == rhs.pairedCompanionUDID && lhs.pairedWatchUDID == rhs.pairedWatchUDID }
        func hash(into hasher: inout Hasher) { hasher.combine(id) }

        fileprivate func isPaired(with phone: Self) -> Bool {
            udid != phone.udid && (pairedCompanionUDID ?? phone.udid) == phone.udid && (phone.pairedWatchUDID ?? udid) == udid && (pairedCompanionUDID != nil || phone.pairedWatchUDID != nil)
        }
    }

    public struct Route: Hashable, Sendable {
        let link: Attachment
        let phone: Attachment?

        public var interface: Accessory.Transport { link.interface }
        public var transport: Accessory.Transport { phone?.interface ?? interface }
        public var companionUDID: String? { phone?.udid }

        fileprivate func read(until deadline: ContinuousClock.Instant) async throws(HostError) -> (identity: Identity, power: Result<Power, HostError>) {
            @Sendable func sample() async throws(HostError) -> (identity: Identity, power: Result<Power, HostError>) {
                let identity = try await link.identity(until: deadline)
                let power = await Result { () async throws(HostError) in try await link.power(until: deadline) }
                try HostError.checkCancellation()
                return (identity, power)
            }
            return switch phone {
            case nil: try await sample()
            case let phone?:
                try await phone.withHeartbeat(until: deadline) { () async throws(HostError) in
                    let identifiers = try await phone.companionIdentifiers(until: deadline)
                    try HostError.require(identifiers.contains(link.udid), .absent(.mobileDevice(link.id)))
                    return try await sample()
                }
            }
        }
    }

    public let udid: String
    public let routes: [Route]
    public private(set) var route: Route?
    private var identity: Identity?
    public private(set) var power: Power?
    public private(set) var issues: [HostError] = []

    init(udid: String, routes: [Route]) { (self.udid, self.routes) = (udid, routes) }

    public var id: String { udid }
    public var interfaces: [Accessory.Transport] { routes.map(\.interface) }
    public var isAttached: Bool { routes.contains { $0.interface != .companion } }
    public var pairedWatchUDID: String? { routes.lazy.compactMap(\.link.pairedWatchUDID).first { !$0.isEmpty } }
    public var name: String? { identity?.name }
    public var deviceClass: OpenEnum<DeviceClass>? { identity?.deviceClass }
    public var modelCode: String? { identity?.modelCode }
    public var bluetoothAddress: BluetoothDevice.Address? { identity?.bluetoothAddress }

    var category: DeviceModel.Category? {
        switch deviceClass {
        case .known(.phone)?: .phone
        case .known(.tablet)?: .tablet
        case .known(.watch)?: .watch
        case .known?, .unknown?: .other
        case nil: routes.contains { $0.interface == .companion } ? .watch : nil
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension MobileDevice {
    public static func changes(overNetwork allowed: some AsyncSequence<Bool, Never> & Sendable) -> some AsyncSequence<Result<[Self], HostError>, Never> & Sendable {
        let attachments = CollectionOfOne(()).async.flatMap { _ in await MobileDiscovery.shared.value.observe() }
        let ending = CollectionOfOne(Result<[Attachment], HostError>.success([])).async
        return combineLatest(chain(attachments, ending), allowed).map { attachments, isAllowed in attachments.map { devices(at: $0, overNetwork: isAllowed) } }.removeDuplicates()
    }

    public static func readings(
        overNetwork allowed: some AsyncSequence<Bool, Never> & Sendable, refreshingOn signals: some AsyncSequence<Void, Never> & Sendable, within limit: Duration
    ) -> some AsyncSequence<Result<Change, HostError>, Never> & Sendable {
        PerIterator {
            ThrowingStream<Result<Change, HostError>, Never> { output in
                let due = Broadcast<Void>()
                async let _: Void = signals.forEach { due.yield(()) }
                let devices = changes(overNetwork: allowed).compactMap { result -> [String: MobileDevice]? in
                    switch result {
                    case .success(let devices): return Dictionary(uniqueKeysWithValues: devices.map { ($0.udid, $0) })
                    case .failure(let error):
                        output.yield(.failure(error))
                        return nil
                    }
                }
                await devices.forEachKeyed(removed: { output.yield(.success(.detached($0))) }) { udid, device in
                    output.yield(.success(.attached(device)))
                    let requests = chain(CollectionOfOne(()).async, due.stream(bufferingPolicy: .bufferingNewest(1)))
                    await requests.prefix { _ in !Task.isCancelled }.forEach { _ in
                        do throws(HostError) { output.yield(.success(.updated(try await device.reading(within: limit)))) } catch .cancelled { return } catch {
                            output.yield(.failure(error))
                            output.yield(.success(device.isAttached ? .updated(device) : .detached(udid)))
                        }
                    }
                }
            }
        }
    }

    static func devices(at attachments: [Attachment], overNetwork isAllowed: Bool) -> [Self] {
        let local = attachments.filter(\.interface.isLocal)
        let available = local + attachments.filter { isAllowed && $0.interface == .network }
        let watches = attachments.filter { $0.interface == .companion }.flatMap { watch in available.filter(watch.isPaired(with:)).map { Route(link: watch, phone: $0) } }
        let routes = Dictionary(grouping: available.map { Route(link: $0, phone: nil) } + watches, by: \.link.udid)
        return routes.map { udid, routes in Self(udid: udid, routes: routes) }.sorted { left, right in left.udid < right.udid }
    }

    public func reading(within limit: Duration) async throws(HostError) -> Self { try await reading(over: routes[...], until: .now + limit, after: (nil, nil)) }

    private func reading(over routes: ArraySlice<Route>, until deadline: ContinuousClock.Instant, after previous: (answer: Self?, failure: HostError?)) async throws(HostError) -> Self {
        switch routes.first {
        case nil:
            var answer = try HostError.require(previous.answer, or: previous.failure ?? .absent(.mobileDevices))
            answer.issues += [previous.failure].compactMap(\.self)
            return answer
        case let route?:
            let outcome = await Result { () async throws(HostError) in try await route.read(until: deadline) }
            try HostError.checkCancellation()
            var answer = self
            switch outcome {
            case .success(let sample):
                (answer.route, answer.identity, answer.power, answer.issues) = (route, sample.identity, sample.power.success, sample.identity.issues)
                return sample.power.failure == nil
                    ? answer : try await reading(over: routes.dropFirst(), until: deadline, after: (previous.answer ?? answer, HostError([previous.failure, sample.power.failure])))
            case .failure(let error): return try await reading(over: routes.dropFirst(), until: deadline, after: (previous.answer, HostError([previous.failure, error])))
            }
        }
    }
}

extension Accessory.Transport {
    init(_ value: AMDeviceInterface) {
        self =
            switch value {
            case .usb: .usb
            case .network: .network
            case .companion: .companion
            case .direct: .direct
            default: .mobile(value.rawValue)
            }
    }
}

extension MobileDevice.Attachment {
    fileprivate func identity(until deadline: ContinuousClock.Instant) async throws(HostError) -> MobileDevice.Identity {
        try await read(.mobileDevice(id), until: deadline) { request async throws(HostError) in try await request.perform { connection async throws(HostError) in try connection.identity(request) } }
    }

    fileprivate func power(until deadline: ContinuousClock.Instant) async throws(HostError) -> MobileDevice.Power {
        try await read(.mobileBattery(id), until: deadline) { request async throws(HostError) in try await request.perform { connection async throws(HostError) in try connection.power(request) } }
    }

    fileprivate func companionIdentifiers(until deadline: ContinuousClock.Instant) async throws(HostError) -> [String] {
        try await read(.mobileDevice(id), until: deadline) { request async throws(HostError) in try await request.service(.companions).companionIdentifiers() }
    }

    fileprivate func withHeartbeat<Value: Sendable>(until deadline: ContinuousClock.Instant, _ operation: @escaping @Sendable () async throws(HostError) -> Value) async throws(HostError) -> Value {
        try await read(.mobileDevice(id), until: deadline) { request async throws(HostError) in try await request.service(.heartbeat).run(during: operation) }
    }
}
