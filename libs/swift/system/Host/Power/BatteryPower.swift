internal import Encoding
public import Foundation
internal import IOKit.pwr_mgt

// --- [TYPES] ---------------------------------------------------------------------------

public struct BatteryPower: Equatable, Sendable {
    public let batteryIntake: Measurement<UnitPower>?
    public let systemInput: Measurement<UnitPower>?
}

extension BatteryPower {
    init(_ properties: [String: Any]) {
        let milliamperes = properties[kIOPMPSAmperageKey].flatMap { raw in decodedProperty(raw, as: Int32.self) ?? decodedProperty(raw, as: UInt32.self).map(Int32.init(bitPattern:)) }
        batteryIntake = properties[kIOPMPSVoltageKey].flatMap { decodedProperty($0, as: UInt32.self) }.flatMap { millivolts in
            milliamperes.map { milliamperes in Measurement(value: Double(millivolts) * Double(milliamperes), unit: .microwatts).converted(to: .watts) }
        }
        systemInput = (properties["PowerTelemetryData"] as? [String: Any])?["SystemPowerIn"].flatMap { raw in
            decodedProperty(raw, as: Double.self).map { milliwatts in Measurement(value: milliwatts, unit: .milliwatts).converted(to: .watts) }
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
