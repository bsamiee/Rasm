public import Foundation
internal import IOKit

// --- [TYPES] ---------------------------------------------------------------------------

public struct BatteryPower: Equatable, Sendable {
    public let batteryIntake: Measurement<UnitPower>?
    public let systemInput: Measurement<UnitPower>?
}

extension BatteryPower {
    init(_ properties: [String: Any]) {
        let (voltage, amperage) = (properties["Voltage"] as? NSNumber, properties["Amperage"] as? NSNumber)
        batteryIntake = voltage.flatMap { voltage in amperage.map { amperage in Measurement(value: Double(voltage.int64Value) * Double(amperage.int64Value), unit: .microwatts).converted(to: .watts) }
        }
        systemInput = ((properties["PowerTelemetryData"] as? [String: Any])?["SystemPowerIn"] as? NSNumber).map { milliwatts in
            Measurement(value: milliwatts.doubleValue, unit: .milliwatts).converted(to: .watts)
        }
    }

    public static var current: Self? {
        get throws(HostError) {
            let battery = unsafe IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"))
            defer { _ = IOObjectRelease(battery) }
            switch battery {
            case IO_OBJECT_NULL: return nil
            default:
                var properties: Unmanaged<CFMutableDictionary>?
                try HostQuery.batteryPower.check(unsafe IORegistryEntryCreateCFProperties(battery, &properties, kCFAllocatorDefault, 0))
                return try unsafe Self(HostQuery.batteryPower.decode(HostQuery.batteryPower.require(properties?.takeRetainedValue())))
            }
        }
    }
}
