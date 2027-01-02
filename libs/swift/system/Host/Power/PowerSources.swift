internal import AsyncAlgorithms
public import CDarwin.PowerSources
internal import Concurrency
internal import Dispatch
public import Encoding
public import Foundation
public import IOKit.ps
internal import IOKit.pwr_mgt
private import MemberwiseInit

// --- [TYPES] ---------------------------------------------------------------------------

public struct PowerSources: Equatable, Sendable {
    public enum Health: Codable, Hashable, Sendable {
        case undefined
        case good
        case fair
        case poor
        case other(String)
        case otherCode(Int)

        init(_ value: String) {
            self =
                switch value {
                case kIOPSGoodValue: .good
                case kIOPSFairValue: .fair
                case kIOPSPoorValue: .poor
                default: .other(value)
                }
        }

        init(code: Int) {
            self =
                switch code {
                case Int(kIOPMUndefinedValue): .undefined
                case Int(kIOPMGoodValue): .good
                case Int(kIOPMFairValue): .fair
                case Int(kIOPMPoorValue): .poor
                default: .otherCode(code)
                }
        }
    }

    @MemberwiseInit(.public) public struct HealthCondition: RawRepresentable, Codable, Hashable, Sendable {
        public static let checkBattery = Self(rawValue: kIOPSCheckBatteryValue)
        public static let permanentFailure = Self(rawValue: kIOPSPermanentFailureValue)

        public let rawValue: String
    }

    @MemberwiseInit(.public) public struct FailureMode: RawRepresentable, Codable, Hashable, Sendable {
        public static let externalInput = Self(rawValue: kIOPSFailureExternalInput)
        public static let safetyOverVoltage = Self(rawValue: kIOPSFailureSafetyOverVoltage)
        public static let safetyUnderVoltage = Self(rawValue: kIOPSFailureSafetyUnderVoltage)
        public static let chargeOverTemperature = Self(rawValue: kIOPSFailureChargeOverTemp)
        public static let dischargeOverTemperature = Self(rawValue: kIOPSFailureDischargeOverTemp)
        public static let cellImbalance = Self(rawValue: kIOPSFailureCellImbalance)
        public static let chargeFET = Self(rawValue: kIOPSFailureChargeFET)
        public static let dischargeFET = Self(rawValue: kIOPSFailureDischargeFET)
        public static let dataFlushFault = Self(rawValue: kIOPSFailureDataFlushFault)
        public static let permanentAFECommunications = Self(rawValue: kIOPSFailurePermanentAFEComms)
        public static let periodicAFECommunications = Self(rawValue: kIOPSFailurePeriodicAFEComms)
        public static let chargeOverCurrent = Self(rawValue: kIOPSFailureChargeOverCurrent)
        public static let dischargeOverCurrent = Self(rawValue: kIOPSFailureDischargeOverCurrent)
        public static let openThermistor = Self(rawValue: kIOPSFailureOpenThermistor)
        public static let fuseBlown = Self(rawValue: kIOPSFailureFuseBlown)
        public static let secondLevelProtection = Self(rawValue: kIOPSFailureSecondLevelProtection)
        public static let afeReadWriteFailure = Self(rawValue: kIOPSFailureAFEReadWriteFail)
        public static let afeComparisonFailure = Self(rawValue: kIOPSFailureAFEComparisonFail)
        public static let activeVoltageImbalance = Self(rawValue: kIOPSFailureVoltageImbalanceActive)
        public static let restingVoltageImbalance = Self(rawValue: kIOPSFailureVoltageImbalanceRest)

        public let rawValue: String
    }

    public struct Adapter: Equatable, Sendable {
        public enum Manufacturer: Hashable, Sendable {
            case name(String)
            case identifier(Int)
        }

        @MemberwiseInit(.public) public struct ErrorFlags: OptionSet, Hashable, Sendable {
            public let rawValue: UInt32

            public static let insufficientAvailablePower = Self(rawValue: UInt32(kIOPSAdapterErrorFlagInsufficientAvailablePower))
            public static let foreignObjectDetected = Self(rawValue: UInt32(kIOPSAdapterErrorFlagForeignObjectDetected))
            public static let needsRepositioning = Self(rawValue: UInt32(kIOPSAdapterErrorFlagDeviceNeedsToBeRepositioned))
        }

        public let adapterID: Int?
        public let name: String?
        public let manufacturer: Manufacturer?
        public let hardwareVersion: String?
        public let firmwareVersion: String?
        public let revision: Int?
        public let serialNumber: Int?
        public let serialString: String?
        public let familyCode: Int?
        public let sourceID: Int?
        public let power: Measurement<UnitPower>?
        public let voltage: Measurement<UnitElectricPotentialDifference>?
        public let amperage: Measurement<UnitElectricCurrent>?
        public let errorFlags: ErrorFlags?
        public let issues: [HostError]
    }

    public enum Supply: Equatable, Sendable {
        case offLine
        case batteryPower
        case acPower
        case upsPower
    }

    public enum TimeRemaining: Hashable, Codable, Sendable {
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

    public enum Readings: Equatable, Sendable {
        case unavailable
        case failed(HostError)
        case read(sources: [Reading], issues: [HostError])
    }

    public struct Reading: Equatable, Sendable {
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

        public struct Identity: Hashable, Sendable {
            public let sourceID: Int?
            public let accessoryIdentifier: String?
            public let groupIdentifier: String?
            public let part: BatteryLevel.Part?

            fileprivate enum Evidence: Hashable {
                case source(Int)
                case accessory(String, BatteryLevel.Part)
                case group(String, BatteryLevel.Part)
            }

            fileprivate var evidence: [Evidence] {
                let accessory: Evidence? =
                    switch (accessoryIdentifier, part) {
                    case (let identifier?, let part?) where !identifier.isEmpty: .accessory(identifier, part)
                    default: nil
                    }
                let group: Evidence? =
                    switch (groupIdentifier, part) {
                    case (let identifier?, let part?) where !identifier.isEmpty:
                        switch part {
                        case .left, .right, .chargingCase: .group(identifier, part)
                        case .single, .combined, .accessory, .position, .service: nil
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

            fileprivate var unit: Unit? { groupIdentifier.map(Unit.group) ?? accessoryIdentifier.map(Unit.accessory) ?? sourceID.map(Unit.source) }
        }

        fileprivate enum Unit: Hashable {
            case group(String)
            case accessory(String)
            case source(Int)
        }

        public let type: Source.Kind?
        public let identity: Identity
        public let name: String?
        public let partName: String?
        public let category: OpenEnum<Category>?
        public let transport: Accessory.Transport?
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

        public let combinedParts: [Reading]
        public let issues: [HostError]

        var kind: DeviceModel.Category? {
            switch category {
            case .known(.headphone)?, .known(.headset)?, .known(.audioBatteryCase)?, .known(.hearingAid)?: .headphones
            case .known(.keyboard)?: .keyboard
            case .known(.mouse)?: .mouse
            case .known(.trackpad)?: .trackpad
            case .known(.speaker)?: .speaker
            case .known(.gameController)?: .controller
            case .known(.watch)?: .watch
            case .known(.batteryCase)?, .known(.pencil)?: .other
            case .known(.unknown)?, .unknown?, nil: nil
            }
        }

        public var battery: BatteryLevel? {
            switch (currentCapacity, maximumCapacity) {
            case (let current?, let maximum?) where isPresent != false:
                BatteryLevel(
                    part: identity.part ?? .single, level: Double(current), maximum: Double(maximum), isCharging: isCharging, lowLevel: lowWarningLevel, shutdownLevel: shutdownWarningLevel,
                    status: .init(
                        isCharged: isCharged, isFinishingCharge: isFinishingCharge, isOptimizedChargingEngaged: isOptimizedChargingEngaged, timeToEmpty: timeToEmpty,
                        timeToFullCharge: timeToFullCharge, health: health, healthCondition: healthCondition, failureModes: failureModes, hasInternalFailure: hasInternalFailure))
            default: nil
            }
        }
    }

    public struct AccessoryGroup: Equatable, Sendable {
        public let primary: Reading
        public let members: [Reading]

        fileprivate init?(_ members: [Reading]) {
            switch members.first(where: { member in member.identity.part != .chargingCase }) ?? members.first {
            case let primary?: (self.primary, self.members) = (primary, members)
            case nil: return nil
            }
        }
    }

    @dynamicMemberLookup public struct Source: Equatable, Identifiable, Sendable {
        public enum Kind: Equatable, Sendable {
            case internalBattery
            case ups
            case accessory
            case other(String)

            fileprivate init(_ value: String) {
                self =
                    switch value {
                    case kIOPSInternalBatteryType: .internalBattery
                    case kIOPSUPSType: .ups
                    case kIOPSAccessoryType: .accessory
                    default: .other(value)
                    }
            }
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
        public let reading: Reading

        public var state: State {
            switch (supply, reading.isCharging) {
            case (.offLine, _): .offLine
            case (_, true?): .charging(timeToFullCharge: reading.timeToFullCharge?.duration, finishing: reading.isFinishingCharge)
            case (.batteryPower, _), (.upsPower, _): .batteryPower(timeToEmpty: reading.timeToEmpty?.duration)
            case (.acPower, _): reading.isCharged == true ? .charged : .acPower
            }
        }

        public subscript<Value>(dynamicMember field: KeyPath<Reading, Value>) -> Value { reading[keyPath: field] }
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

    public let sources: [Source]
    public let accessoryReadings: Readings
    public let provider: Supply
    public let timeRemaining: TimeRemaining
    public let batteryWarningLevel: IOPSLowBatteryWarningLevel
    public let adapterReading: Result<Adapter?, HostError>
    public var powerAdapter: Measurement<UnitPower>? { adapterReading.success.flatMap { $0?.power } }

    public var accessories: [Reading] {
        switch accessoryReadings {
        case .read(let sources, _): sources.filter { accessory in accessory.isPresent != false }
        case .unavailable, .failed: []
        }
    }

    public var accessoryGroups: Result<[AccessoryGroup], HostError> {
        switch accessoryReadings {
        case .failed(let error): .failure(error)
        case .read, .unavailable: .success(accessories.groups)
        }
    }

    public var accessoryIssues: [HostError] {
        switch accessoryReadings {
        case .read(let sources, let issues): issues + (sources + sources.flatMap(\.combinedParts)).flatMap(\.issues)
        case .unavailable, .failed: []
        }
    }
}

extension PowerSources.Adapter {
    init(_ details: [String: Any], query: @escaping (String) -> HostQuery) {
        var fields = HostQuery.Fields(values: details, query: query)
        adapterID = fields.read(kIOPSPowerAdapterIDKey)
        name = fields.read(kIOPSNameKey)
        manufacturer = fields.read(kIOPMPSManufacturerKey, name: Manufacturer.name, code: Manufacturer.identifier)
        hardwareVersion = fields.read("HwVersion")
        firmwareVersion = fields.read("FwVersion")
        revision = fields.read(kIOPSPowerAdapterRevisionKey)
        serialNumber = fields.read(kIOPSPowerAdapterSerialNumberKey)
        serialString = fields.read("SerialString")
        familyCode = fields.read(kIOPSPowerAdapterFamilyKey)
        sourceID = fields.read(kIOPSPowerAdapterSourceKey)
        power = fields.count(kIOPSPowerAdapterWattsKey).map { Measurement(value: Double($0), unit: .watts) }
        voltage = fields.measurement(kIOPMPSAdapterDetailsVoltage, unit: .millivolts) ?? fields.measurement(kIOPSVoltageKey, unit: .millivolts)
        amperage = fields.measurement(kIOPSPowerAdapterCurrentKey, unit: .milliamperes)
        errorFlags = fields.read(kIOPMPSAdapterDetailsErrorFlagsKey, as: ErrorFlags.init(rawValue:))
        issues = fields.issues
    }

    public static var current: Self? {
        get throws(HostError) {
            let details = unsafe IOPSCopyExternalPowerAdapterDetails()?.takeRetainedValue()
            return try details.map { value throws(HostError) in try Self(HostQuery.powerSources.decode(value), query: HostQuery.powerSource) }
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

extension PowerSources.Reading {
    fileprivate enum Origin {
        case system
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
            case .system, .accessory: nil
            }
        let group = description[kIOPSGroupIdentifierKey] == nil ? parent?.groupIdentifier : fields.read(kIOPSGroupIdentifierKey).flatMap(identifier)
        let identity = Identity(
            sourceID: fields.read(kIOPSPowerSourceIDKey), accessoryIdentifier: fields.read(kIOPSAccessoryIdentifierKey).flatMap(identifier), groupIdentifier: group,
            part: fields.read(kIOPSPartIdentifierKey).flatMap(identifier).map(BatteryLevel.Part.init(power:)))
        type = fields.read(kIOPSTypeKey, as: PowerSources.Source.Kind.init(_:))
        self.identity = identity
        name = fields.read(kIOPSNameKey)
        partName = fields.read(kIOPSPartNameKey)
        category = fields.identifier(kIOPSAccessoryCategoryKey)
        transport = fields.read(kIOPSTransportTypeKey, as: Accessory.Transport.init(power:))
        hardwareSerialNumber = fields.read(kIOPSHardwareSerialNumberKey)
        vendorID = fields.read(kIOPSVendorIDKey).flatMap(assigned)
        vendorIDSource = fields.read("Vendor ID Source")
        productID = fields.read(kIOPSProductIDKey).flatMap(assigned)
        supply = fields.read(kIOPSPowerSourceStateKey, as: PowerSources.Supply.init(_:))
        isPresent =
            switch origin {
            case .system: true
            case .accessory, .part: fields.read(kIOPSIsPresentKey)
            }
        isCharging =
            switch origin {
            case .system where type != .accessory: fields.read(kIOPSIsChargingKey)
            case .system, .accessory, .part: fields.read(kIOPSIsChargingKey) { (value: Any) in RegistryEntry.flag(value) }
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
        healthCondition = fields.read(kIOPSBatteryHealthConditionKey, as: PowerSources.HealthCondition.init(rawValue:))
        hasInternalFailure = fields.read(kIOPSInternalFailureKey)
        failureModes =
            switch description[kIOPSBatteryFailureModesKey] {
            case let dictionary as [String: Any] where dictionary.isEmpty: []
            default: fields.elements(kIOPSBatteryFailureModesKey, PowerSources.FailureMode.init(rawValue:))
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
        let reading = PowerSources.Reading(description, origin: .system)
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
        type = try required(reading.type, kIOPSTypeKey)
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
            descriptions: Self.descriptions(in: info, query: .powerSources).map { row throws(HostError) in try row.get() }, accessories: Self.readings(in: .accessories),
            providing: unsafe IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() as String?, remainingSeconds: IOPSGetTimeRemainingEstimate(),
            batteryWarningLevel: IOPSGetBatteryWarningLevel(), adapter: Adapter.current)
    }

    init(
        descriptions: [[String: Any]], accessories: @autoclosure () -> Readings, providing: String?, remainingSeconds: TimeInterval, batteryWarningLevel: IOPSLowBatteryWarningLevel,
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

    public static func readings(in scope: iops_source_scope) -> Readings {
        var sources: CFTypeRef?
        switch unsafe IOPSCopyPowerSources(scope, &sources) {
        case kIOReturnUnsupported: return .unavailable
        default:
            do throws(HostError) {
                let query = scope == .accessories ? HostQuery.accessoryPowerSources : .powerSources
                let rows = try descriptions(in: query.require(sources), query: query)
                return .read(sources: decode(rows.compactMap(\.success)), issues: rows.compactMap(\.failure))
            } catch { return .failed(error) }
        }
    }

    static func decode(_ descriptions: [[String: Any]]) -> [Reading] {
        descriptions.map { description in Reading(description) }.sorted { left, right in (left.identity.sourceID ?? .max) < (right.identity.sourceID ?? .max) }
    }

    // --- [OBSERVATION] ---------------------------------------------------------------------

    public static func observations(
        triggeredBy triggers: Set<Trigger> = Set(Trigger.allCases)
    ) throws(HostError) -> some AsyncSequence<(observedAt: Date, result: Result<Self, HostError>), Never> & Sendable {
        try observations(after: DarwinNotification.deliveries(of: Set(triggers.map(\.notificationName))), now: { Date.now }, Self.init)
    }

    public static func changes(triggeredBy triggers: Set<Trigger> = Set(Trigger.allCases)) throws(HostError) -> some AsyncSequence<Result<Self, HostError>, Never> & Sendable {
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

extension Collection<PowerSources.Reading> {
    var groups: [PowerSources.AccessoryGroup] {
        let units = Dictionary(grouping: filter { source in source.identity.unit != nil }, by: \.identity.unit)
        return units.values.compactMap(PowerSources.AccessoryGroup.init(_:)).sorted { left, right in (left.primary.identity.sourceID ?? .max) < (right.primary.identity.sourceID ?? .max) }
    }

    var batteries: [BatteryLevel] { (filter { source in source.identity.part == .combined } + parts).compactMap(\.battery) }

    var parts: [PowerSources.Reading] {
        let connected = filter { source in source.isPresent != false }
        let children = connected.flatMap(\.combinedParts).filter { part in part.isPresent != false }
        let singles = connected.filter { source in source.combinedParts.isEmpty && source.identity.part != .combined }
        lazy var owner = Self.uniqueMatch(in: singles)
        lazy var part = Self.uniqueMatch(in: children)
        return singles + children.filter { child in owner(child.identity).flatMap { part($0) } == nil }
    }

    private static func uniqueMatch(in rows: [PowerSources.Reading]) -> (PowerSources.Reading.Identity) -> PowerSources.Reading.Identity? {
        let keys = rows.indices.flatMap { index in rows[index].identity.evidence.map { ($0, index) } }
        let byEvidence = Dictionary(grouping: keys, by: \.0)
        return { identity in
            let candidates = identity.evidence.lazy.flatMap { byEvidence[$0] ?? [] }.map(\.1)
            let matches = candidates.filter { identity.agrees(with: rows[$0].identity) }
            return matches.first.flatMap { first in matches.allSatisfy { $0 == first } ? rows[first].identity : nil }
        }
    }
}
