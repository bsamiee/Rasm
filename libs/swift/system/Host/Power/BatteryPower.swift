public import Foundation
internal import IOKit.pwr_mgt

// --- [TYPES] ---------------------------------------------------------------------------

public struct BatteryPower: Equatable, Sendable {
    public let batteryIntake: Measurement<UnitPower>?
    public let systemInput: Measurement<UnitPower>?
}

extension BatteryPower {
    init(_ properties: [String: Any]) {
        let milliamperes = (properties[kIOPMPSAmperageKey] as? Int).map { value in Int32(truncatingIfNeeded: value) }
        batteryIntake = (properties[kIOPMPSVoltageKey] as? Int).flatMap { millivolts in
            milliamperes.map { milliamperes in Measurement(value: Double(millivolts * Int(milliamperes)), unit: .microwatts).converted(to: .watts) }
        }
        systemInput = ((properties["PowerTelemetryData"] as? [String: Any])?["SystemPowerIn"] as? Double).flatMap { milliwatts in
            milliwatts.isFinite ? Measurement(value: milliwatts, unit: .milliwatts).converted(to: .watts) : nil
        }
    }

    public static var current: Self? {
        get throws(HostError) {
            switch RegistryEntry(matching: "AppleSmartBattery") {
            case let battery?: try Self(battery.properties(for: .batteryPower))
            case nil: nil
            }
        }
    }
}
