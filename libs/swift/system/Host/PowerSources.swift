import AsyncAlgorithms
import Errors
package import Foundation
package import IOKit.ps

// --- [MODELS] --------------------------------------------------------------------------

package struct PowerSources: Equatable, Sendable {
    package struct Source: Equatable, Identifiable, Sendable {
        package enum Kind: Equatable, Sendable {
            case internalBattery
            case ups
        }

        package enum State: Equatable, Sendable {
            case offLine
            case batteryPower(timeToEmpty: Duration?)
            case charging(timeToFullCharge: Duration?, finishing: Bool?)
            case charged
            case acPower
        }

        package let id: Int
        package let name: String
        package let type: Kind
        package let state: State
        package let capacity: Double
    }

    package enum Provider: Equatable, Sendable {
        case acPower
        case batteryPower(timeRemaining: Duration?)
        case upsPower(timeRemaining: Duration?)
    }

    package let sources: [Source]
    package let provider: Provider
    package let batteryWarningLevel: IOPSLowBatteryWarningLevel
    package let powerAdapter: Measurement<UnitPower>?
}

extension PowerSources.Source {
    init?(description: [String: Any]) throws(HostError) {
        func field<Value>(_ key: String) throws(HostError) -> Value {
            guard let value = description[key] as? Value else { throw HostError(subject: key, reason: .absent) }
            return value
        }
        guard description[kIOPSIsPresentKey] as? Bool == true else { return nil }
        let named: String = try field(kIOPSTypeKey)
        let type: Kind =
            switch named {
                case kIOPSInternalBatteryType: .internalBattery
                case kIOPSUPSType: .ups
                default: throw HostError(subject: kIOPSTypeKey, reason: .malformed(named))
            }
        let reported: String = try field(kIOPSPowerSourceStateKey)
        let charging: Bool = description[kIOPSIsChargingKey] as? Bool ?? false
        let charged: Bool = description[kIOPSIsChargedKey] as? Bool ?? false
        let state: State =
            switch (reported, charging, charged) {
                case (kIOPSOffLineValue, _, _): .offLine
                case (kIOPSBatteryPowerValue, false, _): .batteryPower(timeToEmpty: Self.time(kIOPSTimeToEmptyKey, in: description))
                case (_, true, _): .charging(timeToFullCharge: Self.time(kIOPSTimeToFullChargeKey, in: description), finishing: description[kIOPSIsFinishingChargeKey] as? Bool)
                case (kIOPSACPowerValue, false, true): .charged
                case (kIOPSACPowerValue, false, false): .acPower
                default: throw HostError(subject: kIOPSPowerSourceStateKey, reason: .malformed(reported))
            }
        let maximum: Int = try field(kIOPSMaxCapacityKey)
        guard maximum > 0 else { throw HostError(subject: kIOPSMaxCapacityKey, reason: .malformed(String(maximum))) }
        try self.init(id: field(kIOPSPowerSourceIDKey), name: field(kIOPSNameKey), type: type, state: state, capacity: Double(field(kIOPSCurrentCapacityKey) as Int) / Double(maximum))
    }

    private static func time(_ key: String, in description: [String: Any]) -> Duration? {
        (description[key] as? Int).flatMap { minutes in minutes < 0 ? nil : .seconds(60 * minutes) }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension PowerSources {
    package init() throws(HostError) {
        guard let info: CFTypeRef = unsafe IOPSCopyPowerSourcesInfo()?.takeRetainedValue() else {
            throw HostError(subject: "IOPSCopyPowerSourcesInfo", reason: .absent)
        }
        guard let list = unsafe IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [AnyObject] else {
            throw HostError(subject: "IOPSCopyPowerSourcesList", reason: .absent)
        }
        let descriptions: [[String: Any]] = try list.map { source throws(HostError) in
            guard let description = unsafe IOPSGetPowerSourceDescription(info, source)?.takeUnretainedValue() as? [String: Any] else {
                throw HostError(subject: "IOPSGetPowerSourceDescription", reason: .absent)
            }
            return description
        }
        let adapter: [String: Any]? = unsafe IOPSCopyExternalPowerAdapterDetails()?.takeRetainedValue() as? [String: Any]
        try self.init(
            descriptions: descriptions,
            providing: unsafe IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() as String?,
            remainingSeconds: IOPSGetTimeRemainingEstimate(),
            batteryWarningLevel: IOPSGetBatteryWarningLevel(),
            adapterWatts: adapter?[kIOPSPowerAdapterWattsKey] as? Int,
        )
    }

    init(
        descriptions: [[String: Any]],
        providing: String?,
        remainingSeconds: TimeInterval,
        batteryWarningLevel: IOPSLowBatteryWarningLevel,
        adapterWatts: Int?,
    ) throws(HostError) {
        let remaining: Duration? =
            switch remainingSeconds {
                case let seconds where seconds.isFinite && seconds >= 0: .seconds(seconds)
                default: nil
            }
        let provider: Provider =
            switch providing {
                case .some(kIOPMACPowerKey): .acPower
                case .some(kIOPMBatteryPowerKey): .batteryPower(timeRemaining: remaining)
                case .some(kIOPMUPSPowerKey): .upsPower(timeRemaining: remaining)
                case let other?: throw HostError(subject: "IOPSGetProvidingPowerSourceType", reason: .malformed(other))
                case nil: throw HostError(subject: "IOPSGetProvidingPowerSourceType", reason: .absent)
            }
        let sources: [Source] = try descriptions.map(Source.init(description:)).compactMap(\.self)
        self.init(
            sources: sources,
            provider: provider,
            batteryWarningLevel: batteryWarningLevel,
            powerAdapter: adapterWatts.map { watts in Measurement(value: Double(watts), unit: .watts) },
        )
    }

    package static func changes() throws(HostError) -> some AsyncSequence<Result<Self, HostError>, Never> & Sendable {
        let wakes: AsyncStream<Void> =
            try Result { () throws(NotifyStatus) in try DarwinNotification.observe([kIOPSNotifyAnyPowerSource, kIOPSNotifyAttach, kIOPSNotifyLowBattery]) }
            .mapError { status in HostError(subject: String(describing: Self.self), reason: .notify(status)) }
            .get()
        return chain([()].async, wakes)
            .map { _ in Result { () throws(HostError) in try Self() } }
            .removeDuplicates()
    }
}
