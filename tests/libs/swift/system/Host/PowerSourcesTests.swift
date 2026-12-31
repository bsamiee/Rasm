internal import CDarwin.PowerSources
internal import CustomDump
internal import Encoding
internal import Fixtures
internal import Foundation
internal import IOKit.ps
internal import Synchronization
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

private var earphone: [String: Any] {
    [
        "Current Capacity": 40, "Is Charging": false, "Is Present": true, "Max Capacity": 100, "Name": "AirPods", "Power Source ID": 7, "Power Source State": "Battery Power",
        "Type": "Accessory Source", "Accessory Category": "Headphone", "Accessory Identifier": "a", "Group Identifier": "pair", "Part Identifier": "Left"
    ]
}

extension [String: Any] { fileprivate func with(_ fields: Self) -> Self { merging(fields) { _, next in next } } }

private func read(
    _ descriptions: [String: Any]..., accessories: PowerSources.AccessoryReadings = .read(sources: [], issues: []), providing provider: String = kIOPMACPowerKey,
    seconds: TimeInterval = kIOPSTimeRemainingUnlimited
) throws(HostError) -> PowerSources {
    try PowerSources(descriptions: descriptions, accessories: accessories, providing: provider, remainingSeconds: seconds, batteryWarningLevel: kIOPSLowBatteryWarningNone, adapterWatts: nil)
}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.timeLimit(.minutes(1))) struct PowerSourcesTests {

    // --- [SOURCES]

    @Test(
        arguments: [
            (["Time to Empty": 90, "Power Source State": "Battery Power"], .batteryPower(timeToEmpty: .seconds(5_400))),
            (["Time to Empty": -1, "Power Source State": "Battery Power"], .batteryPower(timeToEmpty: nil)),
            (["Time to Empty": 0, "Power Source State": "Battery Power"], .batteryPower(timeToEmpty: .zero)),
            (["Is Charging": true, "Current Capacity": 100, "Time to Full Charge": 5], .charging(timeToFullCharge: .seconds(300), finishing: nil)),
            (["Is Charged": true, "Current Capacity": 97], .charged), ([:], .acPower), (["Power Source State": "Off Line"], .offLine)
        ] as [([String: any Sendable], PowerSources.Source.State)]) func tellsWhatABatteryIsDoing(fields: [String: any Sendable], state: PowerSources.Source.State) throws
    { expectNoDifference(try read(battery.with(fields)).sources.map(\.state), [state]) }

    @Test func aDesktopHasNoSourceOrItsUninterruptibleSupplyAlone() throws {
        let desktop = try read()
        expectNoDifference(desktop.sources, [])
        expectNoDifference(desktop.timeRemaining, .unlimited)
        let supplied = try read(ups, battery.with(["Is Present": false]), providing: kIOPMUPSPowerKey, seconds: kIOPSTimeRemainingUnknown)
        expectNoDifference(supplied.provider, .upsPower)
        expectNoDifference(supplied.timeRemaining, .unknown)
        expectNoDifference(supplied.sources.map(\.state), [.batteryPower(timeToEmpty: .seconds(2_520))])
    }

    @Test(arguments: [kIOPSNameKey, kIOPSPowerSourceIDKey, kIOPSCurrentCapacityKey]) func namesTheFieldASourceLacks(key: String) {
        #expect(throws: HostError.absent(.powerSource(key))) { try read(battery.filter { field in field.key != key }) }
    }

    // --- [ACCESSORIES]

    @Test func keepsEveryAccessoryBesideTheFieldsItCannotRead() throws {
        let mouse = earphone.with(["Name": "Mouse", "Power Source ID": 5, "Accessory Category": "Mouse", "Part Identifier": "Unheard Of"])
        let rows = [earphone, earphone.filter { field in field.key != "Power Source State" }, mouse, earphone.with(["Power Source ID": 9, "Current Capacity": "low"])]
        let sources = try read(battery, accessories: .read(sources: PowerSources.accessories(rows), issues: []))
        expectNoDifference(sources.sources.map(\.name), ["InternalBattery-0"])
        expectNoDifference(sources.accessories.map(\.identity.sourceID), [5, 7, 7, 9])
        expectNoDifference(sources.accessories.map(\.capacity), [0.4, 0.4, 0.4, nil])
        expectNoDifference(sources.accessories.map(\.supply), [.batteryPower, .batteryPower, nil, .batteryPower])
        expectNoDifference(sources.accessories.map(\.issues.count), [1, 0, 0, 1])
        expectNoDifference(sources.accessories.first?.issues, [.unrecognized(.powerSource("Part Identifier"), "Unheard Of")])
        expectNoDifference(sources.accessories.first?.identity.part?.rawValue, "Unheard Of")
    }

    @Test(arguments: [
        PowerSources.AccessoryReadings.unavailable, .failed(.absent(.accessoryPowerSources)), .read(sources: [], issues: []), .read(sources: [], issues: [.absent(.accessoryPowerSources)])
    ]) func theReasonForAnEmptyAccessoryListSurvivesBesideTheBattery(readings: PowerSources.AccessoryReadings) throws {
        let sources = try read(battery, accessories: readings)
        expectNoDifference(sources.accessoryReadings, readings)
        expectNoDifference(sources.sources.map(\.name), ["InternalBattery-0"])
        #expect(sources.accessories.isEmpty)
    }

    @Test func anAbsentAccessoryStaysInTheReadingBesideAnUnfamiliarCategory() throws {
        let rows = PowerSources.accessories([earphone.with(["Is Present": false]), earphone.with(["Power Source ID": 8, "Accessory Category": "Glove"])])
        let reading = try read(accessories: .read(sources: rows, issues: [.absent(.powerSources)]))
        expectNoDifference(reading.accessoryReadings, .read(sources: rows, issues: [.absent(.powerSources)]))
        expectNoDifference(reading.accessories.map(\.identity.sourceID), [8])
        expectNoDifference(reading.accessories.first?.category?.rawValue, "Glove")
        expectNoDifference(reading.accessories.first?.issues, [.unrecognized(.powerSource("Accessory Category"), "Glove")])
        expectNoDifference(PowerSources.Trigger.accessoryPowerSource.notificationName, kIOPSAccNotifyPowerSource)
    }

    @Test func countsAPartListedInItsGroupAndAloneOnce() {
        let empty = earphone.with(["Current Capacity": 0])
        let right = earphone.with(["Power Source ID": 8, "Part Identifier": "Right", "Is Charging": true, "Current Capacity": "low"])
        let combined = earphone.with(["Power Source ID": 6, "Part Identifier": "Combined", "Combined Parts": [empty, right]])
        let readings = PowerSources.accessories([combined, empty])
        expectNoDifference(readings.map(\.identity.part), [.combined, .left])
        expectNoDifference(readings.parts.map(\.identity.part), [.left, .right])
        expectNoDifference(readings.parts.map(\.capacity), [0, nil])
        expectNoDifference(readings.parts.map(\.isCharging), [false, true])
    }

    @Test func partsOfTwoGroupsOfOneNameStayApart() {
        let other = earphone.with(["Power Source ID": 17, "Accessory Identifier": "b", "Group Identifier": "other"])
        expectNoDifference(PowerSources.accessories([earphone, other]).parts.map(\.identity.groupIdentifier), ["pair", "other"])
    }

    // --- [OBSERVATION]

    @Test func datesEachReadingWhenItWasDoneAndCarriesAFailure() async throws {
        let (deliveries, delivery) = AsyncStream<Void>.makeStream()
        let reads = Atomic(0)
        let desktop = try read()
        var observations = PowerSources.observations(after: deliveries, now: { .testEpoch.addingTimeInterval(TimeInterval(reads.load(ordering: .relaxed))) }) { () throws(HostError) in
            try HostError.require(reads.add(1, ordering: .relaxed).newValue != 2, .absent(.powerSources))
            return desktop
        }.makeAsyncIterator()
        let opening = try #require(await observations.next(isolation: #isolation))
        delivery.yield()
        let failed = try #require(await observations.next(isolation: #isolation))
        delivery.yield()
        let recovered = try #require(await observations.next(isolation: #isolation))
        expectNoDifference([opening.result, failed.result, recovered.result], [.success(desktop), .failure(.absent(.powerSources)), .success(desktop)])
        expectNoDifference([opening.observedAt, failed.observedAt, recovered.observedAt], [1, 2, 3].map { seconds in Date.testEpoch.addingTimeInterval(seconds) })
    }
}
