internal import CDarwin.PowerSources
internal import CustomDump
internal import Encoding
internal import Fixtures
internal import Foundation
internal import IOKit.ps
internal import Synchronization
internal import TestSupport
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
    _ descriptions: [String: Any]..., accessories: PowerSources.Readings = .read(sources: [], issues: []), providing provider: String = kIOPMACPowerKey,
    seconds: TimeInterval = kIOPSTimeRemainingUnlimited
) throws(HostError) -> PowerSources {
    try PowerSources(descriptions: descriptions, accessories: accessories, providing: provider, remainingSeconds: seconds, batteryWarningLevel: kIOPSLowBatteryWarningNone, adapter: nil)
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
        let sources = try read(battery, accessories: .read(sources: PowerSources.decode(rows), issues: []))
        expectNoDifference(sources.sources.map(\.name), ["InternalBattery-0"])
        expectNoDifference(sources.accessories.map(\.identity.sourceID), [5, 7, 7, 9])
        expectNoDifference(sources.accessories.map { accessory in accessory.battery?.level }, [40, 40, 40, nil])
        expectNoDifference(sources.accessories.map(\.supply), [.batteryPower, .batteryPower, nil, .batteryPower])
        expectNoDifference(sources.accessories.map(\.issues.count), [0, 0, 0, 1])
        expectNoDifference(sources.accessories.first?.battery?.part, .accessory("Unheard Of"))
    }

    @Test(arguments: [PowerSources.Readings.unavailable, .failed(.absent(.accessoryPowerSources)), .read(sources: [], issues: []), .read(sources: [], issues: [.absent(.accessoryPowerSources)])])
    func theReasonForAnEmptyAccessoryListSurvivesBesideTheBattery(readings: PowerSources.Readings) throws {
        let sources = try read(battery, accessories: readings)
        expectNoDifference(sources.accessoryReadings, readings)
        expectNoDifference(sources.sources.map(\.name), ["InternalBattery-0"])
        #expect(sources.accessories.isEmpty)
    }

    @Test func anAbsentAccessoryStaysInTheReadingBesideAnUnfamiliarCategory() throws {
        let rows = PowerSources.decode([earphone.with(["Is Present": false]), earphone.with(["Power Source ID": 8, "Accessory Category": "Glove"])])
        let reading = try read(accessories: .read(sources: rows, issues: [.absent(.powerSources)]))
        expectNoDifference(reading.accessoryReadings, .read(sources: rows, issues: [.absent(.powerSources)]))
        expectNoDifference(reading.accessories.map(\.identity.sourceID), [8])
        expectNoDifference(reading.accessories.first?.category, .unknown("Glove"))
        expectNoDifference(reading.accessories.first?.issues, [.unrecognized(.powerSource("Accessory Category"), "Glove")])
        expectNoDifference(PowerSources.Trigger.accessoryPowerSource.notificationName, kIOPSAccNotifyPowerSource)
    }

    @Test func countsAPartListedInItsGroupAndAloneOnce() {
        let empty = earphone.with(["Current Capacity": 0])
        let right = earphone.with(["Power Source ID": 8, "Part Identifier": "Right", "Is Charging": true, "Current Capacity": "low"])
        let combined = earphone.with(["Power Source ID": 6, "Part Identifier": "Combined", "Combined Parts": [empty, right]])
        let readings = PowerSources.decode([combined, empty])
        expectNoDifference(readings.map(\.identity.part), [.combined, .left])
        expectNoDifference(readings.parts.map(\.identity.part), [.left, .right])
        expectNoDifference(readings.parts.map { part in part.battery?.level }, [0, nil])
        expectNoDifference(readings.parts.map(\.isCharging), [false, true])
    }

    @Test func ordersAccessoriesAndLeavesTheirPartsAsListed() {
        let parts = [9, 4, 6].map { id in earphone.with(["Power Source ID": id, "Accessory Identifier": "part \(id)"]) }
        let rows = [30, 10, 20].map { id in earphone.with(["Power Source ID": id, "Accessory Identifier": "\(id)", "Combined Parts": parts]) }
        let readings = PowerSources.decode(rows)
        expectNoDifference(readings.map(\.identity.sourceID), [10, 20, 30])
        expectNoDifference(readings.map { reading in reading.combinedParts.map(\.identity.sourceID) }, Array(repeating: [9, 4, 6], count: 3))
    }

    @Test func partsOfTwoGroupsOfOneNameStayApart() {
        let other = earphone.with(["Power Source ID": 17, "Accessory Identifier": "b", "Group Identifier": "other"])
        expectNoDifference(PowerSources.decode([earphone, other]).parts.map(\.identity.groupIdentifier), ["pair", "other"])
    }

    @Test func aGroupIsOneAccessoryWithAReadingForEachPart() throws {
        let chargingCase = earphone.with(["Power Source ID": 3, "Name": "Case", "Part Identifier": "Case", "Current Capacity": 90])
        let right = earphone.with(["Power Source ID": 8, "Part Identifier": "Right", "Is Charging": true, "Current Capacity": 80])
        let mouse = earphone.with(["Power Source ID": 5, "Name": "Mouse", "Accessory Category": "Mouse", "Accessory Identifier": "m", "Group Identifier": "", "Part Identifier": "Single"])
        let groups = try read(accessories: .read(sources: PowerSources.decode([chargingCase, earphone, right, mouse]), issues: [])).accessoryGroups.get().map { Accessory(.group($0)) }
        expectNoDifference(groups.map(\.name), ["Mouse", "AirPods"])
        expectNoDifference(groups.map(\.kind), [.mouse, .headphones])
        expectNoDifference(groups.map { group in Dictionary(uniqueKeysWithValues: group.batteries.map { ($0.part, $0.level) }) }, [[.single: 40], [.left: 40, .right: 80, .chargingCase: 90]])
        expectNoDifference(groups.flatMap(\.batteries).filter { $0.isCharging == true }.map(\.part), [.right])
    }

    @Test func aGaugeScalesItsTicksButKeepsTheWarningInPercent() throws {
        let sample = try #require(BatteryLevel(part: .left, level: 3, maximum: 12, resolution: 2, lowLevel: 25))
        #expect(sample.level == 25)
        #expect(abs(sample.resolution - 100 / 6.0) <= sample.resolution.ulp)
        #expect(sample.isLow == true)
        #expect(BatteryLevel(part: .left, level: 26, lowLevel: 25)?.isLow == false)
        #expect(BatteryLevel(part: .left, level: 0)?.isLow == nil)
        expectNoDifference(try JSONDecoder().decode(BatteryLevel.self, from: JSONEncoder().encode(sample)), sample)
    }

    @Test func readsEveryFailureIncludingUnfamiliarOnes() throws {
        let fields: [String: Any] = [kIOPSBatteryHealthConditionKey: kIOPSCheckBatteryValue, kIOPSBatteryFailureModesKey: [kIOPSFailureFuseBlown, "Latch"]]
        let source = try #require(try read(battery.with(fields)).sources.first)
        expectNoDifference(source.healthCondition, .checkBattery)
        expectNoDifference(source.failureModes, [.fuseBlown, .init(rawValue: "Latch")])
        let empty = try #require(try read(battery.with([kIOPSBatteryFailureModesKey: [String: Any]()])).sources.first)
        expectNoDifference(empty.failureModes, [])
    }

    @Test func anAccessoryInTheSystemListUsesTheSameReadingAsTheSeparateInventory() throws {
        let item = earphone.with([kIOPSTransportTypeKey: "Unassigned"])
        let listed = try #require(try read(item).sources.first)
        let separate = try #require(PowerSources.decode([item]).first)
        expectNoDifference(listed.type, .accessory)
        expectNoDifference(separate.type, .accessory)
        expectNoDifference(listed.reading.transport, .power("Unassigned"))
        expectNoDifference(listed.reading.battery, separate.battery)
    }

    @Test func aPowerSourceReportsItsTransportAndBothWarningsWithoutInventingALink() throws {
        let values = earphone.with([kIOPSTransportTypeKey: kIOPSUSBTransportType, kIOPSLowWarnLevelKey: 50, kIOPSDeadWarnLevelKey: 10])
        let source = try #require(PowerSources.decode([values]).first)
        let accessory = Accessory(.power(source))
        let reading = try #require(accessory.batteries.first)
        expectNoDifference(accessory.transports, [.usb])
        #expect(accessory.isAvailable == true)
        #expect(accessory.isConnected == nil)
        #expect(reading.isLow == true)
        #expect(reading.isCritical == false)
        #expect(reading.duration(until: 10, changingBy: -15, per: .seconds(3_600)) == .seconds(7_200))
        #expect(reading.duration(until: 10, changingBy: -Double.leastNonzeroMagnitude, per: .seconds(3_600)) == nil)
        #expect(reading.duration(until: .nan, changingBy: -15, per: .seconds(3_600)) == nil)
        #expect(BatteryLevel(part: .single, level: 40, shutdownLevel: 101) == nil)
        expectNoDifference(try JSONDecoder().decode(BatteryLevel.self, from: JSONEncoder().encode(reading)), reading)
    }

    @Test func chargingAndDrainingKeepTheirOwnEstimatesAndGaugeScale() throws {
        let input = earphone.with([kIOPSBatteryHealthKey: kIOPSFairValue, kIOPSIsChargedKey: false, kIOPSTimeToEmptyKey: 30, kIOPSTimeToFullChargeKey: 5])
        let draining = try #require(PowerSources.decode([input]).first?.battery)
        let charging = try #require(PowerSources.decode([input.with([kIOPSIsChargingKey: true])]).first?.battery)
        expectNoDifference(draining.status.health, .fair)
        expectNoDifference(draining.status.timeToEmpty, .estimate(.seconds(1_800)))
        #expect(draining.status.timeToFullCharge == nil)
        expectNoDifference(charging.status.timeToFullCharge, .estimate(.seconds(300)))
        #expect(charging.status.timeToEmpty == nil)
        #expect(charging.duration(until: 70, changingBy: 10, per: .seconds(60)) == .seconds(180))
        #expect(charging.duration(until: 10, changingBy: -10, per: .seconds(60)) == nil)
        #expect(charging.duration(until: 101, changingBy: 10, per: .seconds(60)) == nil)
    }

    @Test func aGroupUsesTheModelOfAnotherPartWithoutCombiningIdentifiers() throws {
        let right = earphone.with(["Part Identifier": "Right", "Power Source ID": 8, kIOPSProductIDKey: 8_212])
        let left = earphone.with([kIOPSVendorIDKey: 76])
        let complete = right.with([kIOPSVendorIDKey: 76])
        let groups = try [[left, right], [left, complete]].map { rows in try #require(PowerSources.decode(rows).groups.first) }
        expectNoDifference(groups.map { Accessory(.group($0)).modelIdentifier?.productID }, [nil, 8_212])
    }

    @Test func aCombinedLevelIsDistinctFromASingleBattery() {
        let pair = earphone.with(["Part Identifier": "Combined"])
        let single = earphone.with(["Part Identifier": "Single"])
        expectNoDifference(PowerSources.decode([pair, single]).compactMap(\.battery).map(\.part), [.combined, .single])
    }

    @Test(arguments: [-1.0, 101, .nan, .infinity]) func invalidPercentagesAreNotReadings(value: Double) {
        #expect(BatteryLevel(part: .single, level: value) == nil)
        #expect(BatteryLevel(part: .single, level: 50, lowLevel: value) == nil)
        #expect(BatteryLevel(part: .single, level: 50, resolution: value) == nil)
    }

    @Test func warningsFollowTheSamePartWithoutReplacingTheMeasurement() throws {
        let live = try #require(BatteryLevel(part: .left, level: 18, isCharging: true, observedAt: .testEpoch))
        let other = try #require(BatteryLevel(part: .right, level: 80, lowLevel: 4))
        let prior = try #require(BatteryLevel(part: .left, level: 35, lowLevel: 20, shutdownLevel: 5))
        let power = try #require(BatteryLevel(part: .left, level: 25, lowLevel: 25))
        let selected = live.withWarnings(from: [other, power, prior])
        expectNoDifference(selected.lowLevel, 25)
        expectNoDifference(selected.shutdownLevel, 5)
        expectNoDifference(selected.observedAt, live.observedAt)
        #expect(selected.level == 18)
        #expect(selected.duration(until: 10, changingBy: -5, per: .seconds(3_600)) == nil)
        #expect(!selected.matches(live))
    }

    @Test func aSummaryChoosesALivePairThenTheWeakerEarbudBeforeTheCase() throws {
        let pair = try #require(BatteryLevel(part: .combined, level: 70))
        let left = try #require(BatteryLevel(part: .left, level: 75))
        let right = try #require(BatteryLevel(part: .right, level: 65))
        let enclosure = try #require(BatteryLevel(part: .chargingCase, level: 20))
        let samples = [enclosure, left, pair, right]
        expectNoDifference(BatteryLevel.summary(of: samples, by: \.self), pair)
        expectNoDifference(BatteryLevel.summary(of: samples, by: \.self, isStale: { $0 == pair }), right)
        #expect(BatteryLevel.summary(of: [BatteryLevel](), by: \.self) == nil)
    }

    @Test func historyCompactsPlateausAndFallsBackBySourceThenByDate() throws {
        let coarse = try #require(BatteryLevel(part: .single, level: 40, resolution: 10))
        let precise = try #require(BatteryLevel(part: .single, level: 41, lowLevel: 25))
        var history = Battery.History()
        let priority: [Battery.Source] = [.power, .proximity]
        func record(_ levels: [BatteryLevel], from source: Battery.Source, second: TimeInterval) {
            history.record(levels, from: source, at: .testEpoch.addingTimeInterval(second), retaining: 10, preferring: priority)
        }
        record([precise], from: .power, second: 0)
        record([precise], from: .power, second: 1)
        record([precise], from: .power, second: 2)
        record([coarse], from: .proximity, second: 3)
        expectNoDifference(history.samples(for: .single, since: .testEpoch).map(\.date), [.testEpoch, .testEpoch.addingTimeInterval(2)])
        #expect(history.reading(for: .single, preferring: priority)?.level == 41)
        #expect(history.reading(for: .single, preferring: Array(priority.reversed()))?.level == 40)
        record([], from: .power, second: 4)
        #expect(history.reading(for: .single, preferring: priority)?.lowLevel == 25)
        record([], from: .proximity, second: 5)
        #expect(history.reading(for: .single, preferring: priority)?.isStale == true)
        record([coarse], from: .proximity, second: 14)
        #expect(history.samples(for: .single, since: .testEpoch).count == 1)
        let restored = try JSONDecoder().decode(Battery.History.self, from: JSONEncoder().encode(history))
        #expect(restored.reading(for: .single, preferring: priority)?.isStale == true)
    }

    @Test func individualPartsSupersedeTheGroupWithoutErasingTheCase() throws {
        let parts: [BatteryLevel.Part] = [.combined, .left, .accessory("Pack"), .position(0x102), .chargingCase]
        let levels = try parts.map { part in try #require(BatteryLevel(part: part, level: 50)) }
        var history = Battery.History()
        history.record(levels, from: .power, at: .testEpoch, retaining: 60, preferring: [.power])
        let samples = history.readings(preferring: [.power])
        expectNoDifference(Battery.parts(in: samples, isStale: \.isStale).map(\.id), [.left, .accessory("Pack"), .position(0x102), .chargingCase])
        expectNoDifference(Battery.parts(in: samples, isStale: { $0.id != .combined }).map(\.id), [.combined, .chargingCase])
        #expect(samples.first?.fraction == 0.5)
    }

    @Test func decodingCannotBypassTheGaugeLimits() {
        let data = Data(#"{"part":{"single":{}},"level":42,"resolution":0,"status":{}}"#.utf8)
        #expect(throws: DecodingError.self) { try JSONDecoder().decode(BatteryLevel.self, from: data) }
    }

    @Test func disconnectedPartsAndCombinedSourcesSupplyNoLiveLevel() {
        let absent = earphone.with(["Is Present": false, "Part Identifier": "Combined", "Combined Parts": [earphone]])
        #expect(PowerSources.decode([absent]).groups.allSatisfy { Accessory(.group($0)).batteries.isEmpty })
    }

    @Test(arguments: [(20, 50, [40, 2]), (50, 50, [100, 2]), (51, 50, nil), (0, 0, nil)] as [(Int, Int, [Double]?)]) func aGaugeStatesItsLevelAndItsStepInPercent(
        current: Int, maximum: Int, expected: [Double]?
    ) {
        let reading = PowerSources.decode([earphone.with(["Current Capacity": current, "Max Capacity": maximum])]).first?.battery
        expectNoDifference(reading.map { reading in [reading.level, reading.resolution] }, expected)
    }

    @Test func aFailedAccessoryReadingIsNotAnEmptyOne() throws {
        let failed = try read(accessories: .failed(.absent(.accessoryPowerSources))).accessoryGroups
        let unavailable = try read(accessories: .unavailable).accessoryGroups
        expectNoDifference([failed, unavailable], [.failure(.absent(.accessoryPowerSources)), .success([])])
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
        let opening = try await observations.requireNext()
        delivery.yield()
        let failed = try await observations.requireNext()
        delivery.yield()
        let recovered = try await observations.requireNext()
        expectNoDifference([opening.result, failed.result, recovered.result], [.success(desktop), .failure(.absent(.powerSources)), .success(desktop)])
        expectNoDifference([opening.observedAt, failed.observedAt, recovered.observedAt], [1, 2, 3].map { seconds in Date.testEpoch.addingTimeInterval(seconds) })
    }
}
