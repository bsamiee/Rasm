internal import AsyncAlgorithms
public import Encoding
public import Foundation
public import IOKit.ps

// --- [MODELS] --------------------------------------------------------------------------

public struct PowerSources: Equatable, Sendable {
    public struct Source: Equatable, Identifiable, Sendable {
        public enum Kind: Equatable, Sendable {
            case internalBattery
            case ups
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

        var notificationName: String {
            switch self {
            case .sourceDetails: kIOPSNotifyAnyPowerSource
            case .connectedSources: kIOPSNotifyAttach
            case .provider: kIOPSNotifyPowerSource
            case .timeRemaining: kIOPSNotifyTimeRemaining
            case .lowBattery: kIOPSNotifyLowBattery
            }
        }
    }

    public let sources: [Source]
    public let provider: Provider
    public let timeRemaining: TimeRemaining
    public let batteryWarningLevel: IOPSLowBatteryWarningLevel
    public let powerAdapter: Measurement<UnitPower>?
}

extension PowerSources.Source {
    init?(description: [String: Any]) throws(DomainError<HostReason>) {
        switch description[kIOPSIsPresentKey] as? Bool {
        case .some(let present) where present: try self.init(present: description)
        default: return nil
        }
    }

    private init(present description: [String: Any]) throws(DomainError<HostReason>) {
        func field<Value>(_ key: String) throws(DomainError<HostReason>) -> Value {
            switch description[key] as? Value {
            case let value?: value
            case nil: throw .init(subject: key, reason: description[key].map { value in .malformed(String(describing: value)) } ?? .absent)
            }
        }
        let named: String = try field(kIOPSTypeKey)
        let type: Kind =
            switch named {
            case kIOPSInternalBatteryType: .internalBattery
            case kIOPSUPSType: .ups
            default: .other(named)
            }
        let reported: String = try field(kIOPSPowerSourceStateKey)
        let charging = description[kIOPSIsChargingKey] as? Bool == true
        let charged = description[kIOPSIsChargedKey] as? Bool == true
        let state: State =
            switch reported {
            case kIOPSOffLineValue: .offLine
            case kIOPSBatteryPowerValue where !charging: .batteryPower(timeToEmpty: Self.time(kIOPSTimeToEmptyKey, in: description))
            case kIOPSBatteryPowerValue where charging, kIOPSACPowerValue where charging:
                .charging(timeToFullCharge: Self.time(kIOPSTimeToFullChargeKey, in: description), finishing: description[kIOPSIsFinishingChargeKey] as? Bool)
            case kIOPSACPowerValue: charged ? .charged : .acPower
            default: throw .init(subject: kIOPSPowerSourceStateKey, reason: .malformed(reported))
            }
        try self.init(
            id: field(kIOPSPowerSourceIDKey), name: field(kIOPSNameKey), type: type, state: state, currentCapacity: field(kIOPSCurrentCapacityKey), maximumCapacity: field(kIOPSMaxCapacityKey),
            designCapacity: description[kIOPSDesignCapacityKey] as? Int)
    }

    private static func time(_ key: String, in description: [String: Any]) -> Duration? {
        (description[key] as? Int).flatMap { minutes in (0...Int.max / 60).contains(minutes) ? .seconds(60 * minutes) : nil }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension PowerSources {
    public init() throws(DomainError<HostReason>) {
        switch unsafe IOPSCopyPowerSourcesInfo()?.takeRetainedValue() {
        case nil: throw .init(subject: "IOPSCopyPowerSourcesInfo", reason: .absent)
        case let info?:
            switch unsafe IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [AnyObject] {
            case nil: throw .init(subject: "IOPSCopyPowerSourcesList", reason: .absent)
            case let list?:
                let descriptions = try list.map { source throws(DomainError<HostReason>) in
                    switch unsafe IOPSGetPowerSourceDescription(info, source)?.takeUnretainedValue() as? [String: Any] {
                    case let description?: description
                    case nil: throw .init(subject: "IOPSGetPowerSourceDescription", reason: .absent)
                    }
                }
                let adapter = unsafe IOPSCopyExternalPowerAdapterDetails()?.takeRetainedValue() as? [String: Any]
                try self.init(
                    descriptions: descriptions, providing: unsafe IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() as String?, remainingSeconds: IOPSGetTimeRemainingEstimate(),
                    batteryWarningLevel: IOPSGetBatteryWarningLevel(), adapterWatts: adapter?[kIOPSPowerAdapterWattsKey] as? Int)
            }
        }
    }

    init(descriptions: [[String: Any]], providing: String?, remainingSeconds: TimeInterval, batteryWarningLevel: IOPSLowBatteryWarningLevel, adapterWatts: Int?) throws(DomainError<HostReason>) {
        let remaining: TimeRemaining =
            switch remainingSeconds {
            case kIOPSTimeRemainingUnlimited: .unlimited
            case kIOPSTimeRemainingUnknown: .unknown
            case 0..<Double(Int64.max): .estimate(.seconds(remainingSeconds))
            default: throw .init(subject: "IOPSGetTimeRemainingEstimate", reason: .malformed(String(remainingSeconds)))
            }
        let provider: Provider =
            switch providing {
            case .some(kIOPMACPowerKey): .acPower
            case .some(kIOPMBatteryPowerKey): .batteryPower
            case .some(kIOPMUPSPowerKey): .upsPower
            case let other?: throw .init(subject: "IOPSGetProvidingPowerSourceType", reason: .malformed(other))
            case nil: throw .init(subject: "IOPSGetProvidingPowerSourceType", reason: .absent)
            }
        let sources: [Source] = try descriptions.map(Source.init(description:)).compactMap(\.self)
        self.init(
            sources: sources.sorted { $0.id < $1.id }, provider: provider, timeRemaining: remaining, batteryWarningLevel: batteryWarningLevel,
            powerAdapter: adapterWatts.map { watts in Measurement(value: Double(watts), unit: .watts) })
    }

    public static func changes(
        triggeredBy triggers: Set<Trigger> = [.sourceDetails, .connectedSources, .lowBattery]
    ) throws(DomainError<HostReason>) -> some AsyncSequence<Result<Self, DomainError<HostReason>>, Never> & Sendable {
        let names = Trigger.allCases.filter { triggers.contains($0) }.map(\.notificationName)
        let wakes = try DomainError<HostReason>.catching(subject: names.joined(separator: ", "), as: HostReason.notify) { () throws(NotifyStatus) in try DarwinNotification.observe(names) }
        return chain([()].async, wakes).map { _ in Result { () throws(DomainError<HostReason>) in try Self() } }.removeDuplicates()
    }
}
