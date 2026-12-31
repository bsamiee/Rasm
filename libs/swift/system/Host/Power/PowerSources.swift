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

    public struct Accessory: Equatable, Sendable {
        public enum Category: String, CaseIterable, Sendable {
            case headphone = "Headphone"
            case headset = "Headset"
            case audioBatteryCase = "Audio Battery Case"
            case batteryCase = "Battery Case"
            case hearingAid = "HearingAid"
            case speaker = "Speaker"
            case watch = "Watch"
            case gameController = "Game Controller"
            case keyboard = "Keyboard"
            case trackpad = "Trackpad"
            case mouse = "Mouse"
            case pencil = "Pencil"
            case unknown = "Unknown"
        }

        public enum Part: String, CaseIterable, Sendable {
            case left = "Left"
            case right = "Right"
            case enclosure = "Case"
            case single = "Single"
            case combined = "Combined"
            case other = "Other"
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
            case (.batteryPower, true?), (.acPower, true?), (.upsPower, true?): .charging(timeToFullCharge: reading.timeToFullCharge?.duration, finishing: reading.isFinishingCharge)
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
        private(set) var issues: [HostError] = []

        func require<Raw, Value>(_ key: String, as convert: (Raw) -> Value?) throws(HostError) -> Value {
            let raw: Raw = try HostQuery.powerSource(key).decode(values[key])
            return try HostError.require(convert(raw), or: .unrecognized(.powerSource(key), "\(raw)"))
        }

        func require<Value>(_ key: String) throws(HostError) -> Value { try HostQuery.powerSource(key).decode(values[key]) }

        mutating func read<Raw, Value>(_ key: String, as convert: (Raw) -> Value?) -> Value? {
            do throws(HostError) { return try values[key] == nil ? nil : require(key, as: convert) } catch {
                issues.append(error)
                return nil
            }
        }

        mutating func read<Value>(_ key: String) -> Value? { read(key) { (value: Value) in value } }
    }

    public static let defaultTriggers: Set<Trigger> = [.sourceDetails, .connectedSources, .lowBattery, .connectedAccessories, .accessoryDetails, .accessoryPowerSource]

    public let sources: [Source]
    public let accessoryReadings: Result<[Accessory], HostError>
    public let provider: Supply
    public let timeRemaining: TimeRemaining
    public let batteryWarningLevel: IOPSLowBatteryWarningLevel
    public let powerAdapter: Measurement<UnitPower>?

    public var accessories: [Accessory] { ((try? accessoryReadings.get()) ?? []).filter { accessory in accessory.isPresent != false } }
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
    init(_ description: [String: Any]) {
        var fields = PowerSources.Fields(values: description)
        func assigned(_ id: Int) -> Int? { id == 0xffff ? nil : id }
        func estimate(_ minutes: Int32) -> PowerSources.TimeRemaining { minutes < 0 ? .unknown : .estimate(.seconds(60 * Int64(minutes))) }
        identity = Identity(
            sourceID: fields.read(kIOPSPowerSourceIDKey), accessoryIdentifier: fields.read(kIOPSAccessoryIdentifierKey), groupIdentifier: fields.read(kIOPSGroupIdentifierKey),
            part: fields.read(kIOPSPartIdentifierKey, as: Part.init(rawValue:)))
        name = fields.read(kIOPSNameKey)
        partName = fields.read(kIOPSPartNameKey)
        category = fields.read(kIOPSAccessoryCategoryKey, as: Category.init(rawValue:))
        transport = fields.read(kIOPSTransportTypeKey)
        hardwareSerialNumber = fields.read(kIOPSHardwareSerialNumberKey)
        vendorID = fields.read(kIOPSVendorIDKey).flatMap(assigned)
        productID = fields.read(kIOPSProductIDKey).flatMap(assigned)
        supply = fields.read(kIOPSPowerSourceStateKey, as: PowerSources.Supply.init(_:))
        isPresent = fields.read(kIOPSIsPresentKey)
        isCharging = fields.read(kIOPSIsChargingKey)
        isCharged = fields.read(kIOPSIsChargedKey)
        isFinishingCharge = fields.read(kIOPSIsFinishingChargeKey)
        isOptimizedChargingEngaged = fields.read("Optimized Battery Charging Engaged")
        currentCapacity = fields.read(kIOPSCurrentCapacityKey)
        maximumCapacity = fields.read(kIOPSMaxCapacityKey)
        designCapacity = fields.read(kIOPSDesignCapacityKey)
        let (toEmpty, toFull) = (fields.read(kIOPSTimeToEmptyKey, as: estimate), fields.read(kIOPSTimeToFullChargeKey, as: estimate))
        timeToEmpty = supply == .batteryPower && isCharging == false ? toEmpty : nil
        timeToFullCharge = isCharging == true ? toFull : nil
        lowWarningLevel = fields.read(kIOPSLowWarnLevelKey)
        combinedParts = (fields.read(kIOPSCombinedPartsKey) ?? []).map { (part: [String: Any]) in Self(part) }
        issues = fields.issues
    }
}

extension PowerSources.Source {
    fileprivate init(_ description: [String: Any]) throws(HostError) {
        let fields = PowerSources.Fields(values: description)
        let kind: String = try fields.require(kIOPSTypeKey)
        reading = PowerSources.Accessory(description)
        id = try fields.require(kIOPSPowerSourceIDKey)
        name = try fields.require(kIOPSNameKey)
        supply = try fields.require(kIOPSPowerSourceStateKey, as: PowerSources.Supply.init(_:))
        currentCapacity = try fields.require(kIOPSCurrentCapacityKey)
        maximumCapacity = try fields.require(kIOPSMaxCapacityKey)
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
            descriptions: Self.descriptions(in: info), accessories: Result(catching: Self.readAccessories), providing: unsafe IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() as String?,
            remainingSeconds: IOPSGetTimeRemainingEstimate(), batteryWarningLevel: IOPSGetBatteryWarningLevel(),
            adapterWatts: (unsafe IOPSCopyExternalPowerAdapterDetails()?.takeRetainedValue() as? [String: Any])?[kIOPSPowerAdapterWattsKey] as? Int)
    }

    init(
        descriptions: [[String: Any]], accessories: Result<[Accessory], HostError>, providing: String?, remainingSeconds: TimeInterval, batteryWarningLevel: IOPSLowBatteryWarningLevel,
        adapterWatts: Int?
    ) throws(HostError) {
        let present = try descriptions.filter { description throws(HostError) -> Bool in try Fields(values: description).require(kIOPSIsPresentKey) }
        sources = try present.map(Source.init(_:)).sorted { left, right in left.id < right.id }
        accessoryReadings = accessories
        let supplying = try HostQuery.powerSources.require(providing)
        provider = try HostError.require(Supply(supplying), or: .unrecognized(.powerSources, supplying))
        timeRemaining =
            switch remainingSeconds {
            case kIOPSTimeRemainingUnlimited: .unlimited
            case kIOPSTimeRemainingUnknown: .unknown
            case 0..<Double(Int64.max): .estimate(.seconds(remainingSeconds))
            default: throw .outOfRange(.powerSources, remainingSeconds)
            }
        self.batteryWarningLevel = batteryWarningLevel
        powerAdapter = adapterWatts.map { watts in Measurement(value: Double(watts), unit: .watts) }
    }

    private static func descriptions(in info: CFTypeRef) throws(HostError) -> [[String: Any]] {
        let list: [AnyObject] = try unsafe HostQuery.powerSources.decode(IOPSCopyPowerSourcesList(info)?.takeRetainedValue())
        return try list.map { source throws(HostError) in try unsafe HostQuery.powerSources.decode(IOPSGetPowerSourceDescription(info, source)?.takeUnretainedValue()) }
    }

    // --- [ACCESSORIES]

    public static func readAccessories() throws(HostError) -> [Accessory] {
        if #_hasSymbol(IOPSCopyPowerSourcesByType) { return try accessories(descriptions(in: HostQuery.powerSources.require(IOPSCopyPowerSourcesByType(.accessories)))) }
        throw .unsupported(.powerSources)
    }

    static func accessories(_ descriptions: [[String: Any]]) -> [Accessory] {
        descriptions.map(Accessory.init(_:)).sorted { left, right in (left.identity.sourceID ?? .max) < (right.identity.sourceID ?? .max) }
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
                await withTaskExecutorPreference(DispatchQueue.global(qos: .utility)) { () -> (observedAt: Date, result: Result<Self, HostError>) in
                    let result = Result(catching: read)
                    return (observedAt: now(), result: result)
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
