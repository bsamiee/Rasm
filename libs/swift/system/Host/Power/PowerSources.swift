internal import AsyncAlgorithms
internal import CDarwin.PowerSources
internal import Concurrency
internal import Dispatch
public import Encoding
public import Foundation
public import IOKit.ps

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

        public var duration: Duration? {
            switch self {
            case .estimate(let duration): duration
            case .unlimited, .unknown: nil
            }
        }
    }

    public enum AccessoryReadings: Equatable, Sendable {
        case unavailable
        case failed(HostError)
        case read(sources: [Accessory], issues: [HostError])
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

        public struct Identity: Hashable, Sendable {
            public let sourceID: Int?
            public let accessoryIdentifier: String?
            public let groupIdentifier: String?
            public let part: OpenEnum<Part>?

            fileprivate enum Evidence: Hashable {
                case source(Int)
                case accessory(String, OpenEnum<Part>)
                case group(String, Part)
            }

            fileprivate var evidence: [Evidence] {
                let accessory: Evidence? =
                    switch (accessoryIdentifier, part) {
                    case (let identifier?, let part?) where !identifier.isEmpty && !part.rawValue.isEmpty: .accessory(identifier, part)
                    default: nil
                    }
                let group: Evidence? =
                    switch (groupIdentifier, part) {
                    case (let identifier?, .known(let part)?) where !identifier.isEmpty:
                        switch part {
                        case .left, .right, .enclosure: .group(identifier, part)
                        case .single, .combined, .other: nil
                        }
                    default: nil
                    }
                return [sourceID.map(Evidence.source), accessory, group].compactMap(\.self)
            }

            fileprivate func agrees(with other: Self) -> Bool {
                func compatible<Value: Equatable>(_ left: Value?, _ right: Value?) -> Bool { left == nil || right == nil || left == right }
                return compatible(sourceID, other.sourceID) && compatible(accessoryIdentifier, other.accessoryIdentifier) && compatible(groupIdentifier, other.groupIdentifier)
                    && compatible(part, other.part)
            }

            public func matches(_ other: Self) -> Bool { agrees(with: other) && evidence.contains(where: other.evidence.contains) }
        }

        public let identity: Identity
        public let name: String?
        public let partName: String?
        public let category: OpenEnum<Category>?
        public let transport: String?
        public let hardwareSerialNumber: String?
        public let vendorID: Int?
        public let vendorIDSource: Int?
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
        public let nominalCapacity: Int?
        public let timeToEmpty: TimeRemaining?
        public let timeToFullCharge: TimeRemaining?
        public let lowWarningLevel: Double?
        public let shutdownWarningLevel: Double?
        public let maximumErrorPercentage: Int?
        public let voltage: Measurement<UnitElectricPotentialDifference>?
        public let current: Measurement<UnitElectricCurrent>?
        public let temperature: Measurement<UnitTemperature>?
        public let health: Health?
        public let healthCondition: HealthCondition?
        public let failureModes: [FailureMode]?
        public let hasInternalFailure: Bool?

        public let combinedParts: [Accessory]
        public let issues: [HostError]

        private var scale: Double? { maximumCapacity.flatMap { $0 > 0 ? Double($0) : nil } }
        public var capacity: Double? { currentCapacity.flatMap { current in scale.map { Double(current) / $0 } } }
        public var capacityResolution: Double? { scale.map { 1 / $0 } }
    }

    @dynamicMemberLookup public struct Source: Equatable, Identifiable, Sendable {
        public enum Kind: Equatable, Sendable {
            case internalBattery
            case ups
            indirect case accessory(Accessory)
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
        public let reading: Accessory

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

    public static let defaultTriggers: Set<Trigger> = [.sourceDetails, .connectedSources, .lowBattery, .connectedAccessories, .accessoryDetails, .accessoryPowerSource]

    public let sources: [Source]
    public let accessoryReadings: AccessoryReadings
    public let provider: Supply
    public let timeRemaining: TimeRemaining
    public let batteryWarningLevel: IOPSLowBatteryWarningLevel
    public let adapterReading: Result<Adapter?, HostError>
    public var powerAdapter: Measurement<UnitPower>? { adapterReading.success.flatMap { $0?.power } }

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
    fileprivate enum Origin {
        case system
        case accessorySource
        case accessory
        case part(of: Identity)
    }

    fileprivate init(_ description: [String: Any], origin: Origin = .accessory) {
        var fields = HostQuery.Fields(values: description, query: HostQuery.powerSource)
        func assigned(_ id: Int) -> Int? { id == UInt16.max ? nil : id }
        func identifier(_ value: String) -> String? { value.isEmpty ? nil : value }
        func estimate(_ minutes: Int32) -> PowerSources.TimeRemaining? {
            switch minutes {
            case -1: .unknown
            case 0...: .estimate(.seconds(60 * Int64(minutes)))
            default: nil
            }
        }
        let parent: Identity? =
            switch origin {
            case .part(let identity): identity
            case .system, .accessorySource, .accessory: nil
            }
        let group = description[kIOPSGroupIdentifierKey] == nil ? parent?.groupIdentifier : fields.read(kIOPSGroupIdentifierKey).flatMap(identifier)
        let identity = Identity(
            sourceID: fields.read(kIOPSPowerSourceIDKey), accessoryIdentifier: fields.read(kIOPSAccessoryIdentifierKey).flatMap(identifier), groupIdentifier: group,
            part: fields.identifier(kIOPSPartIdentifierKey))
        self.identity = identity
        name = fields.read(kIOPSNameKey)
        partName = fields.read(kIOPSPartNameKey)
        category = fields.identifier(kIOPSAccessoryCategoryKey)
        transport = fields.read(kIOPSTransportTypeKey)
        hardwareSerialNumber = fields.read(kIOPSHardwareSerialNumberKey)
        vendorID = fields.read(kIOPSVendorIDKey).flatMap(assigned)
        vendorIDSource = fields.read("Vendor ID Source")
        productID = fields.read(kIOPSProductIDKey).flatMap(assigned)
        supply = fields.read(kIOPSPowerSourceStateKey, as: PowerSources.Supply.init(_:))
        isPresent =
            switch origin {
            case .system, .accessorySource: true
            case .accessory, .part: fields.read(kIOPSIsPresentKey)
            }
        isCharging =
            switch origin {
            case .system: fields.read(kIOPSIsChargingKey)
            case .accessorySource, .accessory, .part:
                fields.read(kIOPSIsChargingKey) { (value: Any) in
                    decodedProperty(value, as: Bool.self) ?? decodedProperty(value, as: Int.self).flatMap { number in (0...1).contains(number) ? number == 1 : nil }
                }
            }
        isCharged = fields.read(kIOPSIsChargedKey)
        isFinishingCharge = fields.read(kIOPSIsFinishingChargeKey)
        isOptimizedChargingEngaged = fields.read("Optimized Battery Charging Engaged")
        currentCapacity = fields.count(kIOPSCurrentCapacityKey)
        maximumCapacity = fields.count(kIOPSMaxCapacityKey)
        designCapacity = fields.count(kIOPSDesignCapacityKey)
        nominalCapacity = fields.count(kIOPSNominalCapacityKey)
        let (toEmpty, toFull) = (fields.read(kIOPSTimeToEmptyKey, as: estimate), fields.read(kIOPSTimeToFullChargeKey, as: estimate))
        timeToEmpty = supply == .batteryPower && isCharging == false ? toEmpty : nil
        timeToFullCharge = isCharging == true ? toFull : nil
        lowWarningLevel = fields.percentage(kIOPSLowWarnLevelKey)
        shutdownWarningLevel = fields.percentage(kIOPSDeadWarnLevelKey)
        maximumErrorPercentage = fields.count(kIOPSMaxErrKey)
        voltage = fields.measurement(kIOPSVoltageKey, unit: .millivolts)
        current = fields.measurement(kIOPSCurrentKey, unit: .milliamperes)
        temperature = fields.measurement(kIOPSTemperatureKey, unit: .celsius)
        health = fields.read(kIOPSBatteryHealthKey, as: PowerSources.Health.init(_:))
        healthCondition = fields.read(kIOPSBatteryHealthConditionKey, as: PowerSources.HealthCondition.init)
        hasInternalFailure = fields.read(kIOPSInternalFailureKey)
        failureModes =
            switch description[kIOPSBatteryFailureModesKey] {
            case let dictionary as [String: Any] where dictionary.isEmpty: []
            default: fields.elements(kIOPSBatteryFailureModesKey, PowerSources.FailureMode.init)
            }
        combinedParts =
            fields.elements(kIOPSCombinedPartsKey) { (part: [String: Any]) throws(HostError) in
                try HostError.require(parent == nil, .unsupported(.powerSource(kIOPSCombinedPartsKey)))
                return Self(part, origin: .part(of: identity))
            } ?? []
        issues = fields.issues
    }
}

extension PowerSources.Source {
    fileprivate init(_ description: [String: Any]) throws(HostError) {
        let kind: String = try HostQuery.powerSource(kIOPSTypeKey).decode(description[kIOPSTypeKey])
        type =
            switch kind {
            case kIOPSInternalBatteryType: .internalBattery
            case kIOPSUPSType: .ups
            case kIOPSAccessoryType: .accessory(.init(description, origin: .accessorySource))
            default: .other(kind)
            }
        let reading: PowerSources.Accessory =
            switch type {
            case .accessory(let accessory): accessory
            case .internalBattery, .ups, .other: .init(description, origin: .system)
            }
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
    }
}

extension PowerSources {
    public init() throws(HostError) {
        let info = try unsafe HostQuery.powerSources.require(IOPSCopyPowerSourcesInfo()?.takeRetainedValue())
        defer { extendLifetime(info) }
        try self.init(
            descriptions: Self.descriptions(in: info, query: .powerSources).map { row throws(HostError) in try row.get() }, accessories: Self.readAccessories(),
            providing: unsafe IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() as String?, remainingSeconds: IOPSGetTimeRemainingEstimate(),
            batteryWarningLevel: IOPSGetBatteryWarningLevel(), adapter: Adapter.current)
    }

    init(
        descriptions: [[String: Any]], accessories: @autoclosure () -> AccessoryReadings, providing: String?, remainingSeconds: TimeInterval, batteryWarningLevel: IOPSLowBatteryWarningLevel,
        adapter: @autoclosure () throws(HostError) -> Adapter?
    ) throws(HostError) {
        let rows = try descriptions.map { description throws(HostError) -> Source? in
            let present: Bool = try HostQuery.powerSource(kIOPSIsPresentKey).decode(description[kIOPSIsPresentKey])
            return present ? try Source(description) : nil
        }
        sources = rows.lazy.compactMap(\.self).sorted { left, right in left.id < right.id }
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
        adapterReading = Result(catching: adapter)
    }

    private static func descriptions(in info: CFTypeRef, query: HostQuery) throws(HostError) -> [Result<[String: Any], HostError>] {
        let retained = try unsafe query.require(IOPSCopyPowerSourcesList(info)?.takeRetainedValue())
        defer { extendLifetime((info, retained)) }
        let list: [AnyObject] = try query.decode(retained)
        return list.map { source in Result { () throws(HostError) in try unsafe query.decode(IOPSGetPowerSourceDescription(info, source)?.takeUnretainedValue()) } }
    }

    // --- [ACCESSORIES] ---------------------------------------------------------------------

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

    // --- [OBSERVATION] ---------------------------------------------------------------------

    public static func observations(triggeredBy triggers: Set<Trigger> = defaultTriggers) throws(HostError) -> some AsyncSequence<(observedAt: Date, result: Result<Self, HostError>), Never> & Sendable
    { try observations(after: DarwinNotification.deliveries(of: Set(triggers.map(\.notificationName))), now: { Date.now }, Self.init) }

    public static func changes(triggeredBy triggers: Set<Trigger> = defaultTriggers) throws(HostError) -> some AsyncSequence<Result<Self, HostError>, Never> & Sendable {
        try observations(triggeredBy: triggers).map(\.result).removeDuplicates { previous, next in previous.failure == nil && previous == next }
    }

    static func observations(
        after deliveries: AsyncStream<Void>, now: @escaping @Sendable () -> Date, _ read: @escaping @Sendable () throws(HostError) -> Self
    ) -> some AsyncSequence<(observedAt: Date, result: Result<Self, HostError>), Never> & Sendable {
        @Sendable func sample() -> (observedAt: Date, result: Result<Self, HostError>) {
            let result = Result(catching: read)
            return (now(), result)
        }
        return deliveries.compactReadings(
            { await withTaskExecutorPreference(DispatchQueue.global(qos: .utility), isolation: nil) { Task.isCancelled ? nil : sample() } }, removingDuplicates: { _, _ in false })
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Collection<PowerSources.Accessory> {
    public var parts: [PowerSources.Accessory] {
        let connected = filter { source in source.isPresent != false }
        let children = connected.flatMap(\.combinedParts).filter { part in part.isPresent != false }
        let singles = connected.filter { source in source.combinedParts.isEmpty && source.identity.part != .known(.combined) }
        lazy var owner = Self.uniqueMatch(in: singles)
        lazy var part = Self.uniqueMatch(in: children)
        return singles + children.filter { child in owner(child.identity).flatMap { part($0) } == nil }
    }

    private static func uniqueMatch(in rows: [PowerSources.Accessory]) -> (PowerSources.Accessory.Identity) -> PowerSources.Accessory.Identity? {
        let keys = rows.indices.flatMap { index in rows[index].identity.evidence.map { ($0, index) } }
        let byEvidence = Dictionary(grouping: keys, by: \.0)
        return { identity in
            let candidates = identity.evidence.lazy.flatMap { byEvidence[$0] ?? [] }.map(\.1)
            let matches = candidates.filter { identity.agrees(with: rows[$0].identity) }
            return matches.first.flatMap { first in matches.allSatisfy { $0 == first } ? rows[first].identity : nil }
        }
    }
}
