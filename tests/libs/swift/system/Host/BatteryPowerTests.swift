internal import CustomDump
internal import Foundation
internal import Testing

@testable internal import Host

// --- [TESTS] ---------------------------------------------------------------------------

struct BatteryPowerTests {
    @Test(arguments: [(4_000, 50), (-1_500, -18.75)] as [(Int, Double)]) func tellsPowerABatteryTakesInFromPowerItGives(milliamperes: Int, watts: Double) throws {
        let power = BatteryPower(["Voltage": 12_500, "Amperage": milliamperes, "PowerTelemetryData": ["SystemPowerIn": 61_500]])
        expectNoDifference(power.batteryIntake?.value, watts)
        expectNoDifference(power.systemInput?.value, 61.5)
    }

    @Test func leavesOutWhatTheRegistryDoesNotHold() { expectNoDifference(BatteryPower(["Voltage": 12_500]), BatteryPower(batteryIntake: nil, systemInput: nil)) }
}
