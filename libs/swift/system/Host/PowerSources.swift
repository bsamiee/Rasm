import AsyncAlgorithms
package import Concurrency
package import Foundation
package import IOKit.ps

// --- [MODELS] --------------------------------------------------------------------------

package struct PowerSources: Equatable, Sendable {
    package struct Source: Equatable, Identifiable, Sendable {
        package enum State: Equatable, Sendable {
            case offLine
            case batteryPower(timeToEmpty: Duration?)
            case charging(timeToFullCharge: Duration?)
            case charged
            case acPower
        }

        package let id: Int
        package let name: String
        package let state: State
        package let capacity: Double
    }

    package enum Providing: Equatable, Sendable {
        case acPower
        case batteryPower(timeRemaining: Duration?)
        case upsPower(timeRemaining: Duration?)
    }

    package let sources: [Source]
    package let providing: Providing
    package let batteryWarningLevel: IOPSLowBatteryWarningLevel
    package let powerAdapter: Measurement<UnitPower>?
    package let isLowPowerModeEnabled: Bool
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension PowerSources.Source {
    init?(description: [String: Any]) {
        let state: State? =
            switch (description[kIOPSPowerSourceStateKey] as? String, description[kIOPSIsChargingKey] as? Bool, description[kIOPSIsChargedKey] as? Bool) {
                case (.some(kIOPSOffLineValue), _, _): .offLine
                case (.some(kIOPSBatteryPowerValue), .some(false), _): .batteryPower(timeToEmpty: Self.time(kIOPSTimeToEmptyKey, in: description))
                case (.some, .some(true), _): .charging(timeToFullCharge: Self.time(kIOPSTimeToFullChargeKey, in: description))
                case (.some(kIOPSACPowerValue), .some(false), .some(true)): .charged
                case (.some(kIOPSACPowerValue), .some(false), _): .acPower
                case _: nil
            }
        guard
            let state,
            let id = description[kIOPSPowerSourceIDKey] as? Int,
            let name = description[kIOPSNameKey] as? String,
            description[kIOPSIsPresentKey] as? Bool == true,
            let current = description[kIOPSCurrentCapacityKey] as? Int,
            let maximum = description[kIOPSMaxCapacityKey] as? Int,
            maximum > 0
        else { return nil }
        self.init(id: id, name: name, state: state, capacity: Double(current) / Double(maximum))
    }

    private static func time(_ key: String, in description: [String: Any]) -> Duration? {
        (description[key] as? Int).flatMap { (minutes: Int) -> Duration? in minutes < 0 ? nil : .seconds(60 * minutes) }
    }
}

extension PowerSources {
    package init() {
        let info: CFTypeRef? = unsafe IOPSCopyPowerSourcesInfo()?.takeRetainedValue()
        let list: [AnyObject] = unsafe IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [AnyObject] ?? []
        let remaining: Duration? =
            switch IOPSGetTimeRemainingEstimate() {
                case kIOPSTimeRemainingUnknown, kIOPSTimeRemainingUnlimited: nil
                case let seconds: .seconds(seconds)
            }
        let type: String? = unsafe IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() as String?
        let providing: Providing =
            switch type {
                case .some(kIOPMBatteryPowerKey): .batteryPower(timeRemaining: remaining)
                case .some(kIOPMUPSPowerKey): .upsPower(timeRemaining: remaining)
                case _: .acPower
            }
        let adapter: [String: Any]? = unsafe IOPSCopyExternalPowerAdapterDetails()?.takeRetainedValue() as? [String: Any]
        self.init(
            sources: list.compactMap { (source: AnyObject) -> Source? in
                unsafe (IOPSGetPowerSourceDescription(info, source)?.takeUnretainedValue() as? [String: Any]).flatMap(Source.init(description:))
            },
            providing: providing,
            batteryWarningLevel: IOPSGetBatteryWarningLevel(),
            powerAdapter: (adapter?[kIOPSPowerAdapterWattsKey] as? Int).map { (watts: Int) -> Measurement<UnitPower> in Measurement(value: Double(watts), unit: .watts) },
            isLowPowerModeEnabled: ProcessInfo.processInfo.isLowPowerModeEnabled,
        )
    }

    package static func changes() -> some AsyncSequence<Result<Self, DarwinNotificationFailure>, Never> & Sendable {
        let posted = merge(DarwinNotification(name: kIOPSNotifyAnyPowerSource).notifications(), DarwinNotification(name: kIOPSNotifyAttach).notifications())
            .map { (state: Result<UInt64, DarwinNotificationFailure>) -> Result<Void, DarwinNotificationFailure> in state.map { (_: UInt64) -> Void in () } }
        let lowPowerMode = NotificationCenter.default.messages(of: ProcessInfo.processInfo, for: .powerStateDidChange)
            .map { (_: ProcessInfo.PowerStateDidChangeMessage) -> Result<Void, DarwinNotificationFailure> in .success(()) }
        return merge(posted, lowPowerMode)
            .map { (wake: Result<Void, DarwinNotificationFailure>) -> Result<Self, DarwinNotificationFailure> in wake.map { (_: Void) -> Self in Self() } }
            .removeDuplicates()
    }
}
