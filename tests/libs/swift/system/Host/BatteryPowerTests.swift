internal import CustomDump
internal import Foundation
internal import Testing

@testable internal import Host

// --- [TESTS] ---------------------------------------------------------------------------

struct BatteryPowerTests {
    @Test(arguments: [(4_000, 50.0), (-1_500, -18.75), (Int(UInt32(bitPattern: -1_500)), -18.75)]) func tellsPowerABatteryTakesInFromPowerItGives(milliamperes: Int, watts: Double) {
        let power = BatteryPower(["Voltage": 12_500, "Amperage": milliamperes, "PowerTelemetryData": ["SystemPowerIn": 61_500]])
        expectNoDifference(power.batteryIntake?.value, watts)
        expectNoDifference(power.systemInput?.value, 61.5)
    }

    @Test func leavesOutMissingAndNonfiniteMeasurements() {
        let partial = BatteryPower(["Voltage": 12_500])
        expectNoDifference(partial.voltage, Measurement(value: 12_500, unit: .millivolts))
        expectNoDifference(partial.batteryIntake, nil)
        expectNoDifference(partial.systemInput, nil)
        expectNoDifference(BatteryPower(["Voltage": 12_500, "Amperage": 4_000, "PowerTelemetryData": ["SystemPowerIn": Double.nan]]).systemInput, nil)
        expectNoDifference(BatteryPower(["Voltage": 12_500, "Amperage": 4_000, "PowerTelemetryData": ["SystemPowerIn": Double.infinity]]).systemInput, nil)
    }
}
