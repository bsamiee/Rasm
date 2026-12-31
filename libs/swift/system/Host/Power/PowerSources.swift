internal import AsyncAlgorithms
internal import CDarwin.PowerSources
internal import Concurrency
internal import Dispatch
internal import Encoding
public import Foundation
public import IOKit.ps
internal import IOKit.pwr_mgt

// --- [TYPES] ---------------------------------------------------------------------------

public struct PowerSources: Equatable, Sendable {
    public enum Supply: Equatable, Sendable {
        case offLine
        case batteryPower
        case acPower
        case upsPower
    }

    public enum TimeRemaining: Equatable, Sendable {
        case unlimited
        case unknown
        case estimate(Duration)

        public var duration: Duration? { if case .estimate(let duration) = self { duration } else { nil } }
    }

    public enum AccessoryReadings: Equatable, Sendable {
        case unavailable
        case failed(HostError)
        case read(sources: [Accessory], issues: [HostError])
    }

    public struct Accessory: Equatable, Sendable {
        public struct Category: RawRepresentable, CaseIterable, Hashable, Sendable {
            public let rawValue: String
            public init(rawValue: String) { self.rawValue = rawValue }
            public static let headphone = Self(rawValue: "Headphone")
            public static let headset = Self(rawValue: "Headset")
            public static let audioBatteryCase = Self(rawValue: "Audio Battery Case")
            public static let batteryCase = Self(rawValue: "Battery Case")
            public static let hearingAid = Self(rawValue: "HearingAid")
            public static let speaker = Self(rawValue: "Speaker")
            public static let watch = Self(rawValue: "Watch")
            public static let gameController = Self(rawValue: "Game Controller")
            public static let keyboard = Self(rawValue: "Keyboard")
            public static let trackpad = Self(rawValue: "Trackpad")
            public static let mouse = Self(rawValue: "Mouse")
            public static let pencil = Self(rawValue: "Pencil")
            public static let unknown = Self(rawValue: "Unknown")
            public static let allCases: [Self] = [
                .headphone, .headset, .audioBatteryCase, .batteryCase, .hearingAid, .speaker, .watch, .gameController, .keyboard, .trackpad, .mouse, .pencil, .unknown
            ]
        }

        public struct Part: RawRepresentable, CaseIterable, Hashable, Sendable {
            public let rawValue: String
            public init(rawValue: String) { self.rawValue = rawValue }
            public static let left = Self(rawValue: "Left")
            public static let right = Self(rawValue: "Right")
            public static let enclosure = Self(rawValue: "Case")
            public static let single = Self(rawValue: "Single")
            public static let combined = Self(rawValue: "Combined")
            public static let other = Self(rawValue: "Other")
            public static let allCases: [Self] = [.left, .right, .enclosure, .single, .combined, .other]
        }

        public struct Identity: Equatable, Sendable {
            public let sourceID: Int?
            public let accessoryIdentifier: String?
            public let groupIdentifier: String?
            public let part: Part?

            public func matches(_ other: Self) -> Bool {
                func agrees<Value: Equatable>(_ field: KeyPath<Self, Value?>) -> Bool { self[keyPath: field] == nil || other[keyPath: field] == nil || self[keyPath: field] == other[keyPath: field] }
                let isSameSource = sourceID != nil && sourceID == other.sourceID
                let isSamePart = accessoryIdentifier?.isEmpty == false && accessoryIdentifier == other.accessoryIdentifier && part != nil && part == other.part
                return (isSameSource || isSamePart) && agrees(\.sourceID) && agrees(\.accessoryIdentifier) && agrees(\.groupIdentifier) && agrees(\.part)
            }
        }

        public let identity: Identity
        public let name: String?
        public let partName: String?
        public let category: Category?
        public let transport: String?
        public let hardwareSerialNumber: String?
        public let vendorID: Int?
        public let productID: Int?

        public let supply: Supply?
        public let isPresent: Bool?
        public let isCharging: Bool?
        public let isCharged: Bool?
        public let isFinishingCharge: Bool?
        public let isOptimizedChargingEngaged: Bool?

        public let currentCapacity: Int?
        public let maximumCapacity: Int?
        public let designCapacity: Int?
        public let timeToEmpty: TimeRemaining?
        public let timeToFullCharge: TimeRemaining?
        public let lowWarningLevel: Double?

        public let combinedParts: [Accessory]
        public let issues: [HostError]

        public var capacity: Double? { currentCapacity.flatMap { current in maximumCapacity.flatMap { maximum in maximum > 0 ? Double(current) / Double(maximum) : nil } } }
    }

    @dynamicMemberLookup public struct Source: Equatable, Identifiable, Sendable {
        public enum Kind: Equatable, Sendable {
            case internalBattery
            case ups
            case accessory(Accessory)
            case other(String)
        }

        public enum State: Equatable, Sendable {
            case offLine
            case batteryPower(timeToEmpty: Duration?)
            case charging(timeToFullCharge: Duration?, finishing: Bool?)
            case charged
            case acPower
        }

        public let id: Int
        public let name: String
        public let type: Kind
        public let supply: Supply
        public let currentCapacity: Int
        public let maximumCapacity: Int
        private let reading: Accessory

        public var state: State {
            switch (supply, reading.isCharging) {
            case (.offLine, _): .offLine
            case (_, true?): .charging(timeToFullCharge: reading.timeToFullCharge?.duration, finishing: reading.isFinishingCharge)
            case (.batteryPower, _), (.upsPower, _): .batteryPower(timeToEmpty: reading.timeToEmpty?.duration)
            case (.acPower, _): reading.isCharged == true ? .charged : .acPower
            }
        }

        public subscript<Value>(dynamicMember field: KeyPath<Accessory, Value>) -> Value { reading[keyPath: field] }
    }

    public enum Trigger: CaseIterable, Hashable, Sendable {
        case sourceDetails
        case connectedSources
        case provider
        case timeRemaining
        case lowBattery
        case connectedAccessories
        case accessoryDetails
        case accessoryPowerSource

        var notificationName: String {
            switch self {
            case .sourceDetails: kIOPSNotifyAnyPowerSource
            case .connectedSources: kIOPSNotifyAttach
            case .provider: kIOPSNotifyPowerSource
            case .timeRemaining: kIOPSNotifyTimeRemaining
            case .lowBattery: kIOPSNotifyLowBattery
            case .connectedAccessories: kIOPSAccNotifyAttach
            case .accessoryDetails: kIOPSAccNotifyTimeRemaining
            case .accessoryPowerSource: kIOPSAccNotifyPowerSource
            }
        }
    }

    private struct Fields {
        let values: [String: Any]
        var issues: [HostError] = []

        static func capacity(_ value: Int) -> Int? { value >= 0 ? value : nil }

        mutating func read<Raw, Value>(_ key: String, as convert: (Raw) -> Value?) -> Value? {
            let query = HostQuery.powerSource(key)
            do throws(HostError) {
                return try values[key].map { value throws(HostError) in
                    let raw: Raw = try query.decode(value)
                    return try HostError.require(convert(raw), or: .unrecognized(query, "\(raw)"))
                }
            } catch {
                issues.append(error)
                return nil
            }
        }

        mutating func identifier<Value: CaseIterable & Equatable & RawRepresentable>(_ key: String) -> Value? where Value.RawValue == String {
            let value = read(key, as: Value.init(rawValue:))
            value.flatMap { value in Value.allCases.contains(value) ? nil : HostError.unrecognized(.powerSource(key), value.rawValue) }.map { issue in issues.append(issue) }
            return value
        }

        mutating func read<Value>(_ key: String) -> Value? { read(key) { (value: Value) in value } }
    }

    public static let defaultTriggers: Set<Trigger> = [.sourceDetails, .connectedSources, .lowBattery, .connectedAccessories, .accessoryDetails, .accessoryPowerSource]

    public let sources: [Source]
    public let accessoryReadings: AccessoryReadings
    public let provider: Supply
    public let timeRemaining: TimeRemaining
    public let batteryWarningLevel: IOPSLowBatteryWarningLevel
    public let powerAdapter: Measurement<UnitPower>?

    public var accessories: [Accessory] {
        switch accessoryReadings {
        case .read(let sources, _): sources.filter { accessory in accessory.isPresent != false }
        case .unavailable, .failed: []
        }
    }
}

extension PowerSources.Supply {
    fileprivate init?(_ value: String) {
        switch value {
        case kIOPSOffLineValue: self = .offLine
        case kIOPSBatteryPowerValue: self = .batteryPower
        case kIOPSACPowerValue: self = .acPower
        case kIOPMUPSPowerKey: self = .upsPower
        default: return nil
        }
    }
}

extension PowerSources.Accessory {
    init(_ description: [String: Any], nested: Bool = false, accessory: Bool = true) {
        var fields = PowerSources.Fields(values: description)
        func assigned(_ id: Int) -> Int? { id == 0xffff ? nil : id }
        func estimate(_ minutes: Int) -> PowerSources.TimeRemaining? {
            switch minutes {
            case -1: .unknown
            case 0...(Int.max / 60): .estimate(.seconds(60 * minutes))
            default: nil
            }
        }
        identity = Identity(
            sourceID: fields.read(kIOPSPowerSourceIDKey), accessoryIdentifier: fields.read(kIOPSAccessoryIdentifierKey), groupIdentifier: fields.read(kIOPSGroupIdentifierKey),
            part: fields.identifier(kIOPSPartIdentifierKey))
        name = fields.read(kIOPSNameKey)
        partName = fields.read(kIOPSPartNameKey)
        category = fields.identifier(kIOPSAccessoryCategoryKey)
        transport = fields.read(kIOPSTransportTypeKey)
        hardwareSerialNumber = fields.read(kIOPSHardwareSerialNumberKey)
        vendorID = fields.read(kIOPSVendorIDKey).flatMap(assigned)
        productID = fields.read(kIOPSProductIDKey).flatMap(assigned)
        supply = fields.read(kIOPSPowerSourceStateKey, as: PowerSources.Supply.init(_:))
        isPresent = fields.read(kIOPSIsPresentKey)
        isCharging =
            accessory
            ? fields.read(kIOPSIsChargingKey) { (value: Any) in
                decodedProperty(value, as: Bool.self) ?? decodedProperty(value, as: Int.self).flatMap { number in (0...1).contains(number) ? number == 1 : nil }
            } : fields.read(kIOPSIsChargingKey)
        isCharged = fields.read(kIOPSIsChargedKey)
        isFinishingCharge = fields.read(kIOPSIsFinishingChargeKey)
        isOptimizedChargingEngaged = fields.read("Optimized Battery Charging Engaged")
        currentCapacity = fields.read(kIOPSCurrentCapacityKey, as: PowerSources.Fields.capacity)
        maximumCapacity = fields.read(kIOPSMaxCapacityKey, as: PowerSources.Fields.capacity)
        designCapacity = fields.read(kIOPSDesignCapacityKey, as: PowerSources.Fields.capacity)
        let (toEmpty, toFull) = (fields.read(kIOPSTimeToEmptyKey, as: estimate), fields.read(kIOPSTimeToFullChargeKey, as: estimate))
        timeToEmpty = supply == .batteryPower && isCharging == false ? toEmpty : nil
        timeToFullCharge = isCharging == true ? toFull : nil
        lowWarningLevel = fields.read(kIOPSLowWarnLevelKey) { (level: Double) in (0...100).contains(level) ? level : nil }
        let parts: [Any] = fields.read(kIOPSCombinedPartsKey) ?? []
        combinedParts = parts.compactMap { part in
            do throws(HostError) {
                let query = HostQuery.powerSource(kIOPSCombinedPartsKey)
                try HostError.require(!nested, .unsupported(query))
                return try Self(query.decode(part), nested: true)
            } catch {
                fields.issues.append(error)
                return nil
            }
        }
        issues = fields.issues
    }
}

extension PowerSources.Source {
    fileprivate init(_ description: [String: Any]) throws(HostError) {
        let kind: String = try HostQuery.powerSource(kIOPSTypeKey).decode(description[kIOPSTypeKey])
        let reading = PowerSources.Accessory(description, accessory: kind == kIOPSAccessoryType)
        func required<Value>(_ value: Value?, _ key: String) throws(HostError) -> Value {
            let query = HostQuery.powerSource(key)
            return try HostError.require(
                value,
                or: reading.issues.first { issue in
                    switch issue {
                    case .mistyped(query, _), .unrecognized(query, _): true
                    default: false
                    }
                } ?? .absent(query))
        }
        self.reading = reading
        id = try required(reading.identity.sourceID, kIOPSPowerSourceIDKey)
        name = try required(reading.name, kIOPSNameKey)
        supply = try required(reading.supply, kIOPSPowerSourceStateKey)
        currentCapacity = try required(reading.currentCapacity, kIOPSCurrentCapacityKey)
        maximumCapacity = try required(reading.maximumCapacity, kIOPSMaxCapacityKey)
        type =
            switch kind {
            case kIOPSInternalBatteryType: .internalBattery
            case kIOPSUPSType: .ups
            case kIOPSAccessoryType: .accessory(reading)
            default: .other(kind)
            }
    }
}

extension PowerSources {
    public init() throws(HostError) {
        let info = try unsafe HostQuery.powerSources.require(IOPSCopyPowerSourcesInfo()?.takeRetainedValue())
        try self.init(
            descriptions: Self.descriptions(in: info).map { row throws(HostError) in try row.get() }, accessories: Self.readAccessories(),
            providing: unsafe IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() as String?, remainingSeconds: IOPSGetTimeRemainingEstimate(),
            batteryWarningLevel: IOPSGetBatteryWarningLevel(),
            adapterWatts: (unsafe IOPSCopyExternalPowerAdapterDetails()?.takeRetainedValue() as? [String: Any])?[kIOPSPowerAdapterWattsKey].flatMap { value in decodedProperty(value, as: Int.self) })
    }

    init(
        descriptions: [[String: Any]], accessories: @autoclosure () -> AccessoryReadings, providing: String?, remainingSeconds: TimeInterval, batteryWarningLevel: IOPSLowBatteryWarningLevel,
        adapterWatts: Int?
    ) throws(HostError) {
        let present = try descriptions.filter { description throws(HostError) -> Bool in try HostQuery.powerSource(kIOPSIsPresentKey).decode(description[kIOPSIsPresentKey]) }
        sources = try present.map(Source.init(_:)).sorted { left, right in left.id < right.id }
        let supplying = try HostQuery.powerSources.require(providing)
        provider = try HostError.require(Supply(supplying).flatMap { $0 == .offLine ? nil : $0 }, or: .unrecognized(.powerSources, supplying))
        timeRemaining =
            switch remainingSeconds {
            case kIOPSTimeRemainingUnlimited: .unlimited
            case kIOPSTimeRemainingUnknown: .unknown
            case 0..<Double(Int64.max): .estimate(.seconds(remainingSeconds))
            default: throw .outOfRange(.powerSources, remainingSeconds)
            }
        self.batteryWarningLevel = batteryWarningLevel
        accessoryReadings = accessories()
        powerAdapter = adapterWatts.flatMap(Fields.capacity).map { watts in Measurement(value: Double(watts), unit: .watts) }
    }

    private static func descriptions(in info: CFTypeRef, query: HostQuery = .powerSources) throws(HostError) -> [Result<[String: Any], HostError>] {
        let retained = try unsafe query.require(IOPSCopyPowerSourcesList(info)?.takeRetainedValue())
        defer { extendLifetime((info, retained)) }
        let list: [AnyObject] = try query.decode(retained)
        return list.map { source in Result { () throws(HostError) in try unsafe query.decode(IOPSGetPowerSourceDescription(info, source)?.takeUnretainedValue()) } }
    }

    // --- [ACCESSORIES]

    public static func readAccessories() -> AccessoryReadings {
        if #_hasSymbol(IOPSCopyPowerSourcesByType) {
            do throws(HostError) {
                let query = HostQuery.accessoryPowerSources
                let rows = try descriptions(in: query.require(IOPSCopyPowerSourcesByType(.accessories)), query: query)
                return .read(sources: accessories(rows.compactMap(\.success)), issues: rows.compactMap(\.failure))
            } catch { return .failed(error) }
        }
        return .unavailable
    }

    static func accessories(_ descriptions: [[String: Any]]) -> [Accessory] {
        descriptions.map { description in Accessory(description) }.sorted { left, right in (left.identity.sourceID ?? .max) < (right.identity.sourceID ?? .max) }
    }

    // --- [OBSERVATION]

    public static func observations(triggeredBy triggers: Set<Trigger> = defaultTriggers) throws(HostError) -> some AsyncSequence<(observedAt: Date, result: Result<Self, HostError>), Never> & Sendable
    { try observations(after: DarwinNotification.deliveries(of: Set(triggers.map(\.notificationName))), now: { Date.now }, Self.init) }

    public static func changes(triggeredBy triggers: Set<Trigger> = defaultTriggers) throws(HostError) -> some AsyncSequence<Result<Self, HostError>, Never> & Sendable {
        try observations(triggeredBy: triggers).map { observation in observation.result }.removeDuplicates()
    }

    static func observations(
        after deliveries: AsyncStream<Void>, now: @escaping @Sendable () -> Date, _ read: @escaping @Sendable () throws(HostError) -> Self
    ) -> some AsyncSequence<(observedAt: Date, result: Result<Self, HostError>), Never> & Sendable {
        deliveries.compactReadings(
            { @concurrent () async -> (observedAt: Date, result: Result<Self, HostError>)? in
                await withTaskExecutorPreference(DispatchQueue.global(qos: .utility)) { () -> (observedAt: Date, result: Result<Self, HostError>)? in
                    let result = Task.isCancelled ? nil : Result(catching: read)
                    return result.map { result in (observedAt: now(), result: result) }
                }
            }, removingDuplicates: { _, _ in false })
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Collection<PowerSources.Accessory> {
    public var parts: [PowerSources.Accessory] {
        let connected = filter { source in source.isPresent != false }
        let children = connected.flatMap(\.combinedParts).filter { part in part.isPresent != false }
        let singles = connected.filter { source in source.combinedParts.isEmpty && source.identity.part != .combined }
        func isRepeated(_ child: PowerSources.Accessory) -> Bool {
            let owners = singles.filter { single in single.identity.matches(child.identity) }
            return owners.count == 1 && owners.allSatisfy { owner in children.count { other in owner.identity.matches(other.identity) } == 1 }
        }
        return singles + children.filter { child in !isRepeated(child) }
    }
}
