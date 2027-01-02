internal import CustomDump
internal import Foundation
internal import Testing

@testable internal import Host

// --- [TESTS] ---------------------------------------------------------------------------

struct BatteryPowerTests {
    @Test(arguments: [(4_000, 50.0), (-1_500, -18.75), (Int(UInt32(bitPattern: -1_500)), -18.75)]) func tellsPowerABatteryTakesInFromPowerItGives(milliamperes: Int, watts: Double) {
        let power = BatteryPower(["Voltage": 12_500, "Amperage": milliamperes, "PowerTelemetryData": ["SystemPowerIn": 61_500]])
        expectNoDifference(power.instantaneousPower?.value, watts)
        expectNoDifference(power.systemInput?.value, 61.5)
    }

    @Test func batteryLocationsAndChargeStatusPreserveNewHardwareValues() {
        let battery = BatteryPower(["Location": 1002, "ChargeStatus": "HighTemperature"])
        expectNoDifference(battery.location, .right)
        expectNoDifference(battery.chargeStatus, .tooHot)
        let future = BatteryPower(["Location": 1003, "ChargeStatus": "Waiting"])
        expectNoDifference(future.location?.rawValue, 1003)
        expectNoDifference(future.chargeStatus?.rawValue, "Waiting")
    }

    @Test func leavesOutMissingAndNonfiniteMeasurements() {
        let partial = BatteryPower(["Voltage": 12_500])
        expectNoDifference(partial.voltage, Measurement(value: 12_500, unit: .millivolts))
        expectNoDifference(partial.instantaneousPower, nil)
        expectNoDifference(partial.systemInput, nil)
        expectNoDifference(BatteryPower(["Voltage": 12_500, "Amperage": 4_000, "PowerTelemetryData": ["SystemPowerIn": Double.nan]]).systemInput, nil)
        expectNoDifference(BatteryPower(["Voltage": 12_500, "Amperage": 4_000, "PowerTelemetryData": ["SystemPowerIn": Double.infinity]]).systemInput, nil)
    }
}
