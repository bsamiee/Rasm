internal import CDarwin.PowerSources
internal import CasePathsCore
public import Foundation
public import IOKit.ps

// --- [TYPES] ---------------------------------------------------------------------------

public struct PowerSources: Equatable, Sendable {
    public struct Source: Equatable, Identifiable, Sendable {
        public enum Kind: Equatable, Sendable {
            case internalBattery
            case ups
            case accessory(Accessory)
            case other(String)
        }

        public struct Accessory: Equatable, Sendable {
            public enum Category: String, Sendable {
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
            }

            public enum Part: String, Sendable {
                case left = "Left"
                case right = "Right"
                case enclosure = "Case"
                case single = "Single"
                case combined = "Combined"
                case other = "Other"
            }

            public let category: Category?
            public let group: String?
            public let part: Part?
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
        public let state: State
        public let currentCapacity: Int
        public let maximumCapacity: Int
        public let designCapacity: Int?

        public var capacity: Double? { maximumCapacity > 0 ? Double(currentCapacity) / Double(maximumCapacity) : nil }
    }

    public enum Provider: Equatable, Sendable {
        case acPower
        case batteryPower
        case upsPower
    }

    public enum TimeRemaining: Equatable, Sendable {
        case unlimited
        case unknown
        case estimate(Duration)
    }

    public enum Trigger: CaseIterable, Hashable, Sendable {
        case sourceDetails
        case connectedSources
        case provider
        case timeRemaining
        case lowBattery
        case connectedAccessories
        case accessoryDetails

        var notificationName: String {
            switch self {
            case .sourceDetails: kIOPSNotifyAnyPowerSource
            case .connectedSources: kIOPSNotifyAttach
            case .provider: kIOPSNotifyPowerSource
            case .timeRemaining: kIOPSNotifyTimeRemaining
            case .lowBattery: kIOPSNotifyLowBattery
            case .connectedAccessories: "com.apple.system.accpowersources.attach"
            case .accessoryDetails: "com.apple.system.accpowersources.timeremaining"
            }
        }
    }

    public let sources: [Source]
    public let accessories: [Source]
    public let provider: Provider
    public let timeRemaining: TimeRemaining
    public let batteryWarningLevel: IOPSLowBatteryWarningLevel
    public let powerAdapter: Measurement<UnitPower>?
}

extension PowerSources.Source {
    init(_ description: [String: Any]) throws(HostError) {
        func field<Value>(_ key: String) throws(HostError) -> Value {
            let query = HostQuery.powerSourceField(key)
            return try query.decode(query.require(description[key]))
        }
        func time(_ key: String) -> Duration? { (description[key] as? Int).flatMap { minutes in (0...Int.max / 60).contains(minutes) ? .seconds(60 * minutes) : nil } }
        let named: String = try field(kIOPSTypeKey)
        let type: Kind =
            switch named {
            case kIOPSInternalBatteryType: .internalBattery
            case kIOPSUPSType: .ups
            case "Accessory Source":
                .accessory(
                    Accessory(
                        category: (description["Accessory Category"] as? String).flatMap(Accessory.Category.init(rawValue:)), group: description["Group Identifier"] as? String,
                        part: (description["Part Identifier"] as? String).flatMap(Accessory.Part.init(rawValue:))))
            default: .other(named)
            }
        let reported: String = try field(kIOPSPowerSourceStateKey)
        let state: State =
            switch (reported, description[kIOPSIsChargingKey] as? Bool == true) {
            case (kIOPSOffLineValue, _): .offLine
            case (kIOPSBatteryPowerValue, false): .batteryPower(timeToEmpty: time(kIOPSTimeToEmptyKey))
            case (kIOPSBatteryPowerValue, true), (kIOPSACPowerValue, true): .charging(timeToFullCharge: time(kIOPSTimeToFullChargeKey), finishing: description[kIOPSIsFinishingChargeKey] as? Bool)
            case (kIOPSACPowerValue, false): description[kIOPSIsChargedKey] as? Bool == true ? .charged : .acPower
            default: throw .unrecognized(.powerSourceField(kIOPSPowerSourceStateKey), reported)
            }
        try self.init(
            id: field(kIOPSPowerSourceIDKey), name: field(kIOPSNameKey), type: type, state: state, currentCapacity: field(kIOPSCurrentCapacityKey), maximumCapacity: field(kIOPSMaxCapacityKey),
            designCapacity: description[kIOPSDesignCapacityKey] as? Int)
    }
}

extension PowerSources {
    public init() throws(HostError) {
        let info = try unsafe HostQuery.powerSources.require(IOPSCopyPowerSourcesInfo()?.takeRetainedValue())
        let accessories: CFTypeRef? = if #_hasSymbol(IOPSCopyPowerSourcesByType) { IOPSCopyPowerSourcesByType(.accessories) } else { nil }
        let adapter = unsafe IOPSCopyExternalPowerAdapterDetails()?.takeRetainedValue() as? [String: Any]
        try self.init(
            descriptions: Self.descriptions(in: info), accessories: accessories.flatMap { info in Result { () throws(HostError) in try Self.descriptions(in: info) }[case: \.success] } ?? [],
            providing: unsafe IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() as String?, remainingSeconds: IOPSGetTimeRemainingEstimate(),
            batteryWarningLevel: IOPSGetBatteryWarningLevel(), adapterWatts: adapter?[kIOPSPowerAdapterWattsKey] as? Int)
    }

    private static func descriptions(in info: CFTypeRef) throws(HostError) -> [[String: Any]] {
        let list: [AnyObject] = try unsafe HostQuery.powerSourceList.decode(HostQuery.powerSourceList.require(IOPSCopyPowerSourcesList(info)?.takeRetainedValue()))
        return try list.map { source throws(HostError) in
            try unsafe HostQuery.powerSourceDescription.decode(HostQuery.powerSourceDescription.require(IOPSGetPowerSourceDescription(info, source)?.takeUnretainedValue()))
        }
    }

    init(
        descriptions: [[String: Any]], accessories: [[String: Any]], providing: String?, remainingSeconds: TimeInterval, batteryWarningLevel: IOPSLowBatteryWarningLevel, adapterWatts: Int?
    ) throws(HostError) {
        let remaining: TimeRemaining =
            switch remainingSeconds {
            case kIOPSTimeRemainingUnlimited: .unlimited
            case kIOPSTimeRemainingUnknown: .unknown
            case 0..<Double(Int64.max): .estimate(.seconds(remainingSeconds))
            default: throw .outOfRange(.timeRemaining, remainingSeconds)
            }
        let provider: Provider =
            switch try HostQuery.providingSource.require(providing) {
            case kIOPMACPowerKey: .acPower
            case kIOPMBatteryPowerKey: .batteryPower
            case kIOPMUPSPowerKey: .upsPower
            case let other: throw .unrecognized(.providingSource, other)
            }
        let isPresent = { (description: [String: Any]) in description[kIOPSIsPresentKey] as? Bool == true }
        let sources = try descriptions.filter(isPresent).map(Source.init(_:))
        let connected = accessories.filter(isPresent).compactMap { description in Result { () throws(HostError) in try Source(description) }[case: \.success] }
        self.init(
            sources: sources.sorted { left, right in left.id < right.id }, accessories: connected.sorted { left, right in left.id < right.id }, provider: provider, timeRemaining: remaining,
            batteryWarningLevel: batteryWarningLevel, powerAdapter: adapterWatts.map { watts in Measurement(value: Double(watts), unit: .watts) })
    }

    public static func changes(
        triggeredBy triggers: Set<Trigger> = [.sourceDetails, .connectedSources, .lowBattery, .connectedAccessories, .accessoryDetails]
    ) throws(HostError) -> some AsyncSequence<Result<Self, HostError>, Never> & Sendable {
        try DarwinNotification.readings(after: Set(triggers.map(\.notificationName))) { Result { () throws(HostError) in try Self() } }
    }
}
