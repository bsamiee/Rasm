import AsyncAlgorithms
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
    init?(description: [String: Any]) throws(HostFailure) {
        func field<Value>(_ key: String) throws(HostFailure) -> Value {
            guard let value = description[key] as? Value else { throw HostFailure(subject: key, reason: .absent) }
            return value
        }
        guard description[kIOPSIsPresentKey] as? Bool == true else { return nil }
        let named: String = try field(kIOPSTypeKey)
        let type: Kind =
            switch named {
                case kIOPSInternalBatteryType: .internalBattery
                case kIOPSUPSType: .ups
                default: throw HostFailure(subject: kIOPSTypeKey, reason: .malformed(named))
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
                default: throw HostFailure(subject: kIOPSPowerSourceStateKey, reason: .malformed(reported))
            }
        let maximum: Int = try field(kIOPSMaxCapacityKey)
        guard maximum > 0 else { throw HostFailure(subject: kIOPSMaxCapacityKey, reason: .malformed(String(maximum))) }
        try self.init(id: field(kIOPSPowerSourceIDKey), name: field(kIOPSNameKey), type: type, state: state, capacity: Double(field(kIOPSCurrentCapacityKey) as Int) / Double(maximum))
    }

    private static func time(_ key: String, in description: [String: Any]) -> Duration? {
        (description[key] as? Int).flatMap { minutes in minutes < 0 ? nil : .seconds(60 * minutes) }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension PowerSources {
    package init() throws(HostFailure) {
        guard let info: CFTypeRef = unsafe IOPSCopyPowerSourcesInfo()?.takeRetainedValue() else { throw HostFailure(subject: "IOPSCopyPowerSourcesInfo", reason: .absent) }
        guard let list = unsafe IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [AnyObject] else { throw HostFailure(subject: "IOPSCopyPowerSourcesList", reason: .absent) }
        let remaining: Duration? =
            switch IOPSGetTimeRemainingEstimate() {
                case kIOPSTimeRemainingUnknown, kIOPSTimeRemainingUnlimited: nil
                case let seconds: .seconds(seconds)
            }
        let provider: Provider =
            switch unsafe IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() as String? {
                case .some(kIOPMACPowerKey): .acPower
                case .some(kIOPMBatteryPowerKey): .batteryPower(timeRemaining: remaining)
                case .some(kIOPMUPSPowerKey): .upsPower(timeRemaining: remaining)
                case let other?: throw HostFailure(subject: "IOPSGetProvidingPowerSourceType", reason: .malformed(other))
                case nil: throw HostFailure(subject: "IOPSGetProvidingPowerSourceType", reason: .absent)
            }
        let sources: [Source?] = try list.map { source throws(HostFailure) -> Source? in
            guard let description = unsafe IOPSGetPowerSourceDescription(info, source)?.takeUnretainedValue() as? [String: Any] else {
                throw HostFailure(subject: "IOPSGetPowerSourceDescription", reason: .absent)
            }
            return try Source(description: description)
        }
        let adapter: [String: Any]? = unsafe IOPSCopyExternalPowerAdapterDetails()?.takeRetainedValue() as? [String: Any]
        self.init(
            sources: sources.compactMap(\.self),
            provider: provider,
            batteryWarningLevel: IOPSGetBatteryWarningLevel(),
            powerAdapter: (adapter?[kIOPSPowerAdapterWattsKey] as? Int).map { watts in Measurement(value: Double(watts), unit: .watts) },
        )
    }

    package static func changes() throws(HostFailure) -> some AsyncSequence<Result<Self, HostFailure>, Never> & Sendable {
        let wakes: AsyncStream<Void>
        do throws(DarwinNotification.Failure) {
            wakes = try DarwinNotification.observe([kIOPSNotifyAnyPowerSource, kIOPSNotifyAttach, kIOPSNotifyLowBattery])
        } catch {
            throw HostFailure(subject: String(describing: Self.self), reason: .notify(error))
        }
        return chain([()].async, wakes)
            .map { _ in Result { () throws(HostFailure) in try Self() } }
            .removeDuplicates()
    }
}
