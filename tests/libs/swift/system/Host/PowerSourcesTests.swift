internal import CustomDump
internal import Foundation
internal import IOKit.ps
internal import Testing

@testable internal import Host

// --- [FIXTURES] ------------------------------------------------------------------------

private var battery: [String: Any] {
    [
        "Battery Provides Time Remaining": 1, "BatteryHealth": "Good", "Current": 0, "Current Capacity": 76, "DesignCycleCount": 1000, "Is Charged": false, "Is Charging": false, "Is Present": true,
        "Max Capacity": 100, "Name": "InternalBattery-0", "Power Source ID": 9_961_571, "Power Source State": "AC Power", "Time to Empty": 0, "Time to Full Charge": -1, "Transport Type": "Internal",
        "Type": "InternalBattery"
    ]
}

private var ups: [String: Any] {
    [
        "Current Capacity": 90, "Is Charging": false, "Is Present": true, "Max Capacity": 100, "Name": "Back-UPS", "Power Source ID": 2_031_619, "Power Source State": "Battery Power",
        "Time to Empty": 42, "Transport Type": "USB", "Type": "UPS", "Vendor ID": 1309
    ]
}

private func read(_ descriptions: [[String: Any]], accessories: [[String: Any]] = [], providing provider: String, seconds: TimeInterval) throws(HostError) -> PowerSources {
    try PowerSources(descriptions: descriptions, accessories: accessories, providing: provider, remainingSeconds: seconds, batteryWarningLevel: kIOPSLowBatteryWarningNone, adapterWatts: nil)
}

// --- [TESTS] ---------------------------------------------------------------------------

struct PowerSourcesTests {
    @Test func readsALaptopOnItsAdapterAndOnItsBattery() throws {
        let plugged = try read([battery], providing: kIOPMACPowerKey, seconds: kIOPSTimeRemainingUnlimited)
        expectNoDifference(plugged.sources.map(\.state), [.acPower])
        expectNoDifference(plugged.timeRemaining, .unlimited)
        let discharging = battery.merging(["Power Source State": kIOPSBatteryPowerValue, "Time to Empty": 90]) { _, next in next }
        let unplugged = try read([discharging], providing: kIOPMBatteryPowerKey, seconds: 5_400)
        expectNoDifference(
            unplugged.sources,
            [
                .init(
                    id: 9_961_571, name: "InternalBattery-0", type: .internalBattery, state: .batteryPower(timeToEmpty: .seconds(5_400)), currentCapacity: 76, maximumCapacity: 100, designCapacity: nil
                )
            ])
        expectNoDifference(unplugged.timeRemaining, .estimate(.seconds(5_400)))
    }

    @Test func readsADesktopWithNoSourceAndOneOnAnUninterruptibleSupply() throws {
        expectNoDifference(try read([], providing: kIOPMACPowerKey, seconds: kIOPSTimeRemainingUnlimited).sources, [])
        let supplied = try read([ups, battery.merging(["Is Present": false]) { _, next in next }], providing: kIOPMUPSPowerKey, seconds: kIOPSTimeRemainingUnknown)
        expectNoDifference(supplied.provider, .upsPower)
        expectNoDifference(supplied.sources.map(\.type), [.ups])
        expectNoDifference(supplied.sources.map(\.state), [.batteryPower(timeToEmpty: .seconds(2_520))])
    }

    @Test func namesTheFieldASourceLacks() {
        let failure = #expect(throws: HostError.self) { try read([battery.filter { field in field.key != kIOPSNameKey }], providing: kIOPMACPowerKey, seconds: kIOPSTimeRemainingUnlimited) }
        expectNoDifference(failure, .absent(.powerSourceField(kIOPSNameKey)))
    }

    @Test func keepsTheBatteryOfTheMacBesideAnAccessoryItCannotRead() throws {
        let ear: [String: Any] = [
            "Current Capacity": 40, "Is Charging": false, "Is Present": true, "Max Capacity": 100, "Name": "AirPods", "Power Source ID": 7, "Power Source State": "Battery Power",
            "Type": "Accessory Source", "Accessory Category": "Headphone", "Group Identifier": "pair", "Part Identifier": "Left"
        ]
        let mouse = ear.merging(["Name": "Mouse", "Power Source ID": 5, "Accessory Category": "Mouse", "Part Identifier": "Unheard Of"]) { _, next in next }
        let stateless = ear.filter { field in field.key != "Power Source State" }
        let sources = try read([battery], accessories: [ear, stateless, mouse], providing: kIOPMACPowerKey, seconds: kIOPSTimeRemainingUnlimited)
        expectNoDifference(sources.sources.map(\.name), ["InternalBattery-0"])
        expectNoDifference(sources.accessories.map(\.type), [.accessory(.init(category: .mouse, group: "pair", part: nil)), .accessory(.init(category: .headphone, group: "pair", part: .left))])
    }
}
