internal import AsyncAlgorithms
internal import CasePathsCore
internal import Concurrency
internal import CoreHID
internal import CustomDump
internal import Encoding
internal import Foundation
internal import TestSupport
internal import Testing

@testable internal import HIDDevices

// --- [FIXTURES] ------------------------------------------------------------------------

// --- [DIRECTORY]

private let reconnection = handshake("11 FF", status: "0C") + [feature("22 01", at: "0E", version: "02")]

// --- [SENSORS]

private let resolutionLists: [(words: String, resolutions: [UInt16])] = [("00 C8 E0 32 1F 40", Array(stride(from: 200, through: 8_000, by: 50))), ("00 C8 E0 32 01 2D", [200, 250, 300, 301])]
private let malformedLists: [(words: String, offset: Int)] = [("00 C8 E0 00 01 2D", 7), ("E0 32 01 2D", 5), ("00 C8 E0 32", 7), ("00 C8 E0 32 E0 10 01 2D", 7), ("01 2D E0 32 00 C8", 7), ("00 00", 5)]

private func sensor(_ words: String, current: String = "02 EE") -> [Exchange] {
    ["11 FF 0D 0t > 11 FF 0D 0t 01", "11 FF 0D 1t 00 > 11 FF 0D 1t 00 \(words)", "11 FF 0D 2t 00 > 11 FF 0D 2t 00 \(current) 03 E8"]
}

private func interval(_ active: String) -> [Exchange] { ["11 FF 12 0t > 11 FF 12 0t 8B", "11 FF 12 1t > 11 FF 12 1t \(active)"] }

// --- [IDENTITY]

private let unit = HIDPP.Identity.Unit(vendorID: 0x046D, modelIDs: [0x1234, 0x5678, 0x9ABC], id: wire("12 34 56 78"))

private let identities: [(version: String, flags: String, serialRead: [Exchange], unit: HIDPP.Identity.Unit?, mask: UInt16?, extensionByte: UInt8?, serial: Result<Data, DeviceError>?)] = [
    ("00", "01", [], nil, nil, nil, nil), ("01", "01", [], unit, 0x0D, nil, nil), ("03", "01", [], unit, 0x0D, 7, nil), ("04", "00", [], unit, 0x0D, 7, nil),
    ("04", "01", ["11 FF 02 2t > 11 FF 02 2t 41 42 43 31 32 33 58 59 5A 34 35 36"], unit, 0x0D, 7, .success(Data("ABC123XYZ456".utf8))),
    ("04", "01", ["11 FF 02 2t > 11 FF FF 02 2t 02"], unit, 0x0D, 7, .failure(.refused(report("11 FF FF 02 21 02 @20"))))
]

private let batteries: [(version: String, flags: String, status: String, percentage: UInt8?, power: UInt8?, fast: UInt8?, removable: UInt8?)] = [
    ("03", "01", "10 FF 08 1t 00 01 01", nil, nil, nil, nil), ("05", "03", "10 FF 08 1t 00 01 01", 0, nil, nil, nil), ("03", "03", "11 FF 08 1t 63 01 01 01 02 03", 99, 1, nil, nil),
    ("04", "03", "11 FF 08 1t 64 01 01 01 02 03", 100, 1, 2, nil), ("05", "03", "11 FF 08 1t 65 01 01 01 02 03", nil, 1, 2, 3), ("05", "01", "11 FF 08 1t 32 01 01", nil, nil, 0, 0)
]

// --- [NAMES]

private let marketing: [Exchange] = [
    "11 FF 03 0t > 11 FF 03 0t 12", "11 FF 03 1t 00 > 11 FF 03 1t 41 42 43 44 45 46 47 48 49 4A 4B 4C 4D 4E 4F 50", "11 FF 03 1t 10 > 11 FF 03 1t 51 52", "11 FF 03 2t > 11 FF 03 2t 03"
]

private let splitCharacter: [Exchange] = ["11 FF 07 0t > 11 FF 07 0t 10 1E 02", "11 FF 07 1t 00 > 11 FF 07 1t 00 41 41 41 41 41 41 41 41 41 41 41 41 41 41 C3"]
private let defaultName: Exchange = "11 FF 07 2t 00 > 11 FF 07 2t 00 4D 58"
private let names: [Exchange] = marketing + splitCharacter + ["11 FF 07 1t 0F > 11 FF 07 1t 0F A9", defaultName]
private let namedMouse: [Exchange] = directMouse + [feature("00 05", at: "03")] + marketing + [feature("00 07", at: "07")] + splitCharacter

private let secondChunks: [(chunk: Exchange, friendly: Result<String, DeviceError>)] = [
    ("11 FF 07 1t 0F > 11 FF 07 1t 0F A9", .success("AAAAAAAAAAAAAAé")), ("11 FF 07 1t 0F > 11 FF 07 1t 00 B1 | 11 FF 07 1t 0F A9", .success("AAAAAAAAAAAAAAé")),
    (Exchange("11 FF 07 1t 0F > 11 FF 07 1t 00 A9").failing(with: .coreHID(.timeout)), .failure(.coreHID(.timeout)))
]

// --- [HOSTS]

private let (hostCount, hostInformation, thirdHost): (Exchange, Exchange, Exchange) = (
    "11 FF 0A 0t > 11 FF 0A 0t 03 00 01", "11 FF 0B 0t > 11 FF 0B 0t 03 08 03 00", "11 FF 0B 1t 02 > 11 FF 0B 1t 02 01 04 02 0F 1C"
)

private func thirdHostDetails(lastPage: String = "41") -> [Exchange] {
    [
        "11 FF 0B 2t 02 00 00 > 11 FF 0B 2t 02 40 00 01 02 03 04 05 06 07 08 09 0A 0B 0C 0D", "11 FF 0B 2t 02 01 00 > 11 FF 0B 2t 02 \(lastPage) 10 11 12 13 14 15 16 17 18 19 1A 1B 1C 1D",
        "11 FF 0B 7t 02 > 11 FF 0B 7t 02 06 1B 00 03 00 01", "11 FF 0B 3t 02 00 > 11 FF 0B 3t 02 00 41 41 41 41 41 41 41 41 41 41 41 41 41 C3", "11 FF 0B 3t 02 0E > 11 FF 0B 3t 02 0E A9"
    ]
}

private func hosts(information: Exchange = hostInformation, lastPage: String = "41") -> [Exchange] {
    let tables = [feature("18 14", at: "0A", version: "02"), hostCount, feature("18 15", at: "0B", version: "02"), information]
    let others: [Exchange] = [
        "11 FF 0A 2t > 11 FF 0A 2t 47 00 12", "11 FF 0A 4t > 11 FF 0A 4t 01", "11 FF 0B 1t 00 > 11 FF 0B 1t 00 01 04 00 00 1C", "11 FF 0B 7t 00 > 11 FF 0B 7t 00 06 1B 00 02",
        "11 FF 0B 1t 01 > 11 FF FF 0B 1t 02", "11 FF 0B 7t 01 > 11 FF 0B 7t 01 00", thirdHost
    ]
    return tables + others + thirdHostDetails(lastPage: lastPage)
}

// --- [WHEELS]

private let wheelLayouts: [(layout: HIDPP.Wheel.Layout, horizontal: [Int16?])] = [(.vertical, [nil, nil]), (.twoAxis, [-2, 3])]
private let thumbwheelTimings: [(flags: String, unit: String, elapsed: Duration?)] = [("0F", "03 E8", .milliseconds(5)), ("0E", "03 E8", nil), ("0F", "00 00", nil)]

private func wheel(_ mode: String) -> [Exchange] { ["11 FF 0F 0t > 11 FF 0F 0t 0F 1C 18 18", "11 FF 0F 1t > 11 FF 0F 1t \(mode)", "11 FF 0F 3t > 11 FF 0F 3t 01"] }

// --- [SMARTSHIFT]

private let shifts: [(change: HIDPP.SmartShift.Change, request: String, state: String, fields: [HIDPP.Field], active: HIDPP.SmartShift.Threshold, stored: HIDPP.SmartShift.Threshold)] = [
    (.init(stored: .quarterTurnsPerSecond(10)), "00 00 0A", "02 0A 0A", [.threshold, .storedThreshold], .quarterTurnsPerSecond(10), .quarterTurnsPerSecond(10)),
    (.init(active: .quarterTurnsPerSecond(51)), "00 33 00", "02 33 0C", [.threshold], .quarterTurnsPerSecond(51), .quarterTurnsPerSecond(12)),
    (.init(active: .never), "00 FF 00", "02 FF 0C", [.threshold], .never, .quarterTurnsPerSecond(12))
]

private func torque(_ value: String, flags: String = "01") -> [Exchange] { ["11 FF 1B 0t > 11 FF 1B 0t \(flags) 0C 32 64", "11 FF 1B 1t > 11 FF 1B 1t 02 0A \(value)"] }

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.timeLimit(.minutes(1))) struct FeatureTests {

    // --- [DIRECTORY]

    @Test func anUnlistedFeatureRetainsAllFourFunctionBitsAndItsPayload() async throws {
        let exchange: [Exchange] = [feature("F0 79", at: "08", version: "01"), "11 FF 08 Ft AA 55 > 11 FF 08 Ft 10 20"]
        try await Conversation(with: bluetoothMouse, directMouse, exchange).mouse { mouse in
            let reply = try await mouse.call(0xF079, function: 15, arguments: [0xAA, 0x55], until: deadline)
            #expect(reply.feature.id == 0xF079)
            expectNoDifference(Array(reply.parameters.prefix(2)), [0x10, 0x20])
            await #expect(throws: DeviceError.unsupportedReport) { try await mouse.call(0xF079, function: 16, until: deadline) }
        }
    }

    @Test(arguments: [("11 00 00 1t 02 01 nn", UInt8(0)), ("11 FF 00 1t 02 01 nn", 0xFF), ("11 00 00 1t 02 09 00 | 11 FF 00 1t 02 01 nn", 0xFF)]) func bluetoothUsesTheAddressThatEchoedTheNonce(
        replies: String, address: UInt8
    ) async throws {
        let root = "11 \([address].hexEncodedString()) 00 0t"
        try await Conversation(with: bluetoothMouse, ["11 FF 00 1t 00 00 nn > \(replies)", "\(root) 1D 4B > \(root) 04"]).mouse { mouse in
            #expect(mouse.version == HIDPP.Version(address: address, protocolNumber: 2, software: 1, isLegacy: false))
            #expect(mouse.target.address == address)
            let status = try mouse.wirelessStatus.get()
            #expect(status?.index == 4)
        }
    }

    @Test(arguments: ["01 00 FE", "00 01 01"]) func aDirectReconnectOrReconfigurationRetiresTheDirectory(status: String) async throws {
        try await Conversation(with: bluetoothMouse, directMouse, [feature("22 01", at: "0D", version: "02")], reconnection).mouse(observing: allReports) { mouse in
            let old = try #require(try await mouse.read(HIDPP.feature(0x2201), until: deadline))
            mouse.connection.deliver("11 FF 04 00 \(status)")
            await #expect(throws: DeviceError.staleTarget) { try await mouse.read(HIDPP.feature(0x2201), until: deadline) }
            let fresh = if case .direct(let fresh) = try await mouse.connection.hidpp(until: deadline) { fresh } else { mouse }
            #expect(try await fresh.read(HIDPP.feature(0x2201), until: deadline)?.index == 0x0E)
            #expect(fresh.target != old.target)
            let notices = try await Array(mouse.connection.events().prefix(4)).compactMap(\.notification)
            expectNoDifference(notices.map(\.target), [old.target])
            let bytes = if case .wireless(let status, let request, let reason)? = notices.first?.kind { [status, request, reason] } else { [UInt8]() }
            expectNoDifference(bytes, Array(wire(status)))
        }
    }

    @Test func aRowContradictingAnEarlierLookupFailsAlone() async throws {
        let rows: [Exchange] = ["11 FF 01 0t > 11 FF 01 0t 02", "11 FF 01 1t 01 > 11 FF 01 1t 22 01 00 02", "11 FF 01 1t 02 > 11 FF 01 1t 18 91"]
        let lookups = [feature("22 01", at: "0D", version: "02"), feature("00 01", at: "01", version: "02")]
        try await Conversation(with: bluetoothMouse, directMouse, lookups, rows).mouse { mouse in
            _ = try await mouse.read(HIDPP.feature(0x2201), until: deadline)
            let directory = try await mouse.read(HIDPP.features, until: deadline)
            expectNoDifference(directory.map { row in row.mapError(\.stage).map(\.id) }, [.failure(.conflict), .success(0x1891)])
        }
    }

    @Test func theDirectoryExcludesRootAndKeepsUnnamedAndFailedRowsInPlace() async throws {
        let rows: [Exchange] = [
            "11 FF 01 0t > 11 FF 01 0t 04", "11 FF 01 1t 01 > 11 FF 01 1t 00 01 00 02", "11 FF 01 1t 02 > 11 FF FF 01 1t 07", "11 FF 01 1t 03 > 11 FF 01 1t 18 91 68 07",
            "11 FF 01 1t 04 > 11 FF 01 1t 1D 4B"
        ]
        try await Conversation(with: bluetoothMouse, directMouse, [feature("00 01", at: "01", version: "02")], rows).mouse { mouse in
            let directory = try await mouse.read(HIDPP.features, until: deadline)
            expectNoDifference(directory.map { row in row.mapError(\.stage).map(\.id) }, [.success(1), .failure(.refused(report("11 FF FF 01 11 07 @20"))), .success(0x1891), .success(0x1D4B)])
            let unnamed = HIDPP.Feature(target: mouse.target, id: 0x1891, index: 3, flags: .init(rawValue: 0x68), version: 7)
            #expect(try await mouse.read(HIDPP.feature(0x1891), until: deadline) == unnamed)
            #expect(try await mouse.read(HIDPP.feature(0), until: deadline)?.index == 0)
        }
    }

    @Test func moreCompletedQueriesThanTagsReuseThem() async throws {
        let count = Array(repeating: Exchange("11 FF 0D 0t > 11 FF 0D 0t 01"), count: 36)
        try await Conversation(with: bluetoothMouse, directMouse, [feature("22 01", at: "0D", version: "02")], count).mouse { mouse in
            try await count.async.forEach { _ in
                let sensors = try await mouse.read(HIDPP.sensorCount, until: deadline)
                #expect(sensors == 1)
            }
        }
    }

    @Test func anUnansweredLookupKeepsItsTagFromAnotherFeature() async throws {
        let lost = Exchange("11 FF 00 01 22 01").failing(with: .coreHID(.timeout))
        try await Conversation(with: bluetoothMouse, directMouse, [lost, "11 FF 00 02 18 14 > 11 FF 00 02 0A 00 01", "11 FF 00 02 81 00 > 11 FF 00 02 00"]).mouse { mouse in
            let error = await #expect(throws: DeviceError.self) { try await mouse.read(HIDPP.feature(0x2201), until: deadline) }
            #expect(error?.stage == .coreHID(.timeout))
            let (found, absent) = (try await mouse.read(HIDPP.feature(0x1814), until: deadline), try await mouse.read(HIDPP.feature(0x8100), until: deadline))
            #expect(found?.index == 0x0A)
            #expect(absent == nil)
        }
    }

    // --- [SENSORS]

    @Test(arguments: resolutionLists) func aCapturedListExpandsItsStrideAndKeepsAnOffStrideEnd(words: String, resolutions: [UInt16]) async throws {
        try await Conversation(with: bluetoothMouse, directMouse, [feature("22 01", at: "0D", version: "02")], sensor(words)).mouse { mouse in
            let sensor = try await mouse.read(HIDPP.sensor(at: 0), until: deadline)
            expectNoDifference(sensor.resolutions, resolutions)
            #expect(sensor.current == 750)
            #expect(sensor.defaultDPI == 1_000)
            await #expect(throws: DeviceError.unsupportedReport) { try await mouse.write(HIDPP.dpi, 751, expecting: sensor, until: deadline) }
        }
    }

    @Test(arguments: malformedLists) func aMalformedStrideProducesNoSensor(words: String, offset: Int) async throws {
        try await Conversation(with: bluetoothMouse, directMouse, [feature("22 01", at: "0D", version: "01")], sensor(words).dropLast()).mouse { mouse in
            await #expect(throws: DeviceError.malformed(wire("11 FF 0D 11 00 \(words) @20"), offset: offset)) { try await mouse.read(HIDPP.sensor(at: 0), until: deadline) }
        }
    }

    @Test func anotherSensorsReplyCannotAnswerForTheRequestedIndex() async throws {
        let reads: [Exchange] = [
            "11 FF 0D 0t > 11 FF 0D 0t 02", "11 FF 0D 1t 00 > 11 FF 0D 1t 01 03 20 | 11 FF 0D 1t 00 00 C8 01 90", "11 FF 0D 2t 00 > 11 FF 0D 2t 01 03 20 03 20 | 11 FF 0D 2t 00 01 90 00 C8"
        ]
        try await Conversation(with: bluetoothMouse, directMouse, [feature("22 01", at: "0D", version: "02")], reads).mouse { mouse in
            let sensor = try await mouse.read(HIDPP.sensor(at: 0), until: deadline)
            expectNoDifference(sensor.resolutions, [200, 400])
            #expect(sensor.current == 400)
        }
    }

    @Test func aSeventhWordNeedsItsLayoutThroughTheEditAndReadback() async throws {
        let words = "00 C8 01 90 02 58 03 20 03 E8 04 B0 05 78"
        let (before, after) = (sensor(words, current: "03 20"), sensor(words, current: "05 78"))
        let edit: [Exchange] = ["11 FF 0D 3t 00 05 78 > 11 FF 0D 3t 00 05 78"]
        try await Conversation(with: bluetoothMouse, directMouse, [feature("22 01", at: "0D", version: "01")], before.dropLast(), before, before, edit, after).mouse { mouse in
            await #expect(throws: DeviceError.unsupportedReport) { try await mouse.read(HIDPP.sensor(at: 0), until: deadline) }
            let sensor = try await mouse.read(HIDPP.sensor(at: 0, layout: .sevenWords), until: deadline)
            let (prior, now) = try await mouse.write(HIDPP.dpi, 1_400, expecting: sensor, until: deadline).confirmed([HIDPP.Field.sensitivity(0)])
            expectNoDifference([prior.current, now.current], [800, 1_400])
            expectNoDifference(now.resolutions, [200, 400, 600, 800, 1_000, 1_200, 1_400])
        }
    }

    @Test func anIntervalNeedsSupportAndHostMode() async throws {
        let edit: [Exchange] = [feature("81 00", at: "00"), "11 FF 12 2t 04 > 11 FF 12 2t 04"]
        try await Conversation(with: bluetoothMouse, directMouse, [feature("80 60", at: "12")], interval("02"), interval("02"), edit, interval("04")).mouse { mouse in
            let reading = try await mouse.read(HIDPP.reportInterval, until: deadline)
            expectNoDifference(reading.supported, [1, 2, 4, 8])
            await #expect(throws: DeviceError.unsupportedReport) { try await mouse.write(HIDPP.reportRate, 3, expecting: reading, until: deadline) }
            let (prior, now) = try await mouse.write(HIDPP.reportRate, 4, expecting: reading, until: deadline).confirmed([HIDPP.Field.reportInterval])
            expectNoDifference([prior.active, now.active], [2, 4])
        }
        let onboard: [Exchange] = [feature("81 00", at: "13"), "11 FF 13 2t > 11 FF 13 2t 01"]
        try await Conversation(with: bluetoothMouse, directMouse, [feature("80 60", at: "12")], interval("02"), interval("02"), onboard).mouse { mouse in
            let reading = try await mouse.read(HIDPP.reportInterval, until: deadline)
            await #expect(throws: DeviceError.unsupportedRoute) { try await mouse.write(HIDPP.reportRate, 4, expecting: reading, until: deadline) }
        }
    }

    // --- [IDENTITY]

    @Test(arguments: identities) func identityReadsOnlyWhatItsVersionAndFlagsAdvertise(
        version: String, flags: String, serialRead: [Exchange], unit: HIDPP.Identity.Unit?, mask: UInt16?, extensionByte: UInt8?, serial: Result<Data, DeviceError>?
    ) async throws {
        let read: [Exchange] = [feature("00 03", at: "02", version: version), "11 FF 02 0t > 11 FF 02 0t 03 12 34 56 78 00 0D 12 34 56 78 9A BC 07 \(flags) 00"]
        try await Conversation(with: bluetoothMouse, directMouse, read, serialRead).mouse { mouse in
            let identity = try await mouse.read(HIDPP.identity, until: deadline)
            #expect(identity.entityCount == 3)
            expectNoDifference(identity.unit, unit)
            #expect(identity.transports?.rawValue == mask)
            #expect(identity.extensionByte == extensionByte)
            expectNoDifference(identity.serial?.mapError(\.stage), serial)
        }
    }

    @Test func firmwareKeepsEveryEntityBesideARefusalAndANondecimalBuild() async throws {
        let entities: [Exchange] = [
            feature("00 03", at: "02", version: "04"), "11 FF 02 0t > 11 FF 02 0t 04", "11 FF 02 1t 00 > 11 FF 02 1t 00 52 42 4D 22 00 00 03 01",
            "11 FF 02 1t 01 > 11 FF 02 1t 01 42 4C 31 69 00 00 03 00", "11 FF 02 1t 02 > 11 FF FF 02 1t 07", "11 FF 02 1t 03 > 11 FF 02 1t 05 52 42 54 1A 20 00 A9 00 01 02 03 04 05 06 07"
        ]
        let rows = try await Conversation(with: bluetoothMouse, directMouse, entities).mouse { mouse in try await mouse.read(HIDPP.firmware, until: deadline) }
        expectNoDifference(rows.map { $0.mapError(\.stage).map(\.index) }, [.success(0), .success(1), .failure(.refused(report("11 FF FF 02 11 07 @20"))), .success(3)])
        let versions = rows.compactMap(\.success)
        expectNoDifference(versions.map(\.type), [.known(.application), .known(.bootloader), .known(.softDevice)])
        expectNoDifference(versions.map(\.isActive), [true, false, false])
        expectNoDifference(versions.map(\.prefix), ["RBM", "BL1", "RBT"].map { Data($0.utf8) })
        expectNoDifference(versions.map(\.version), [2_200, 6_900, nil])
        expectNoDifference(versions.map(\.build), [3, 3, 169])
        let other = try #require(versions.last)
        #expect(other.rawVersion == 0x1A20)
        #expect(other.transport == wire("01 02 03 04 05 06 07"))
    }

    @Test(arguments: batteries) func aBatteryReadsOnlyFieldsItsReplyVersionAndCapabilitiesCarry(
        version: String, flags: String, status: String, percentage: UInt8?, power: UInt8?, fast: UInt8?, removable: UInt8?
    ) async throws {
        let read: [Exchange] = ["10 FF 00 0t 10 04 > 10 FF 00 0t 08 00 \(version)", "10 FF 08 0t > 10 FF 08 0t 0F \(flags)", "10 FF 08 1t > \(status)"]
        try await Conversation(with: usbMouse(), shortMouse, read).mouse { mouse in
            let battery = try await mouse.read(HIDPP.unifiedBattery, until: deadline)
            #expect(battery.capabilities.bands == 0x0F)
            #expect(battery.status.rawPercentage == wire(status)[4])
            #expect(battery.status.level == .critical && battery.status.charge == .known(.charging))
            expectNoDifference([battery.status.percentage, battery.status.externalPower?.rawValue, battery.status.fastCharging, battery.status.removable], [percentage, power, fast, removable])
        }
    }

    @Test func onlyLaterBatteryNoticesUseANewlyReadPercentageCapability() async throws {
        let read: [Exchange] = ["10 FF 00 0t 10 04 > 10 FF 00 0t 08 00 05", "10 FF 08 0t > 10 FF 08 0t 0F 03", "10 FF 08 1t > 10 FF 08 1t 2A 04 00"]
        try await Conversation(with: usbMouse(), shortMouse, read).mouse(observing: allReports) { mouse in
            _ = try await mouse.read(HIDPP.feature(0x1004), until: deadline)
            mouse.connection.deliver("10 FF 08 00 00 01 01")
            _ = try await mouse.read(HIDPP.unifiedBattery, until: deadline)
            mouse.connection.deliver("10 FF 08 00 00 01 01")
            let percentages = try await Array(mouse.connection.events().prefix(7)).compactMap(\.notification).map { notice in
                if case .battery(let status) = notice.kind { status.percentage } else { UInt8?.none }
            }
            expectNoDifference(percentages, [nil, 0])
        }
    }

    // --- [NAMES]

    @Test(arguments: secondChunks) func namesJoinOffsetPrefixedPagesBeforeDecoding(chunk: Exchange, friendly: Result<String, DeviceError>) async throws {
        try await Conversation(with: bluetoothMouse, namedMouse, [chunk, defaultName]).mouse { mouse in
            let names = try await mouse.read(HIDPP.names, until: deadline)
            expectNoDifference(names.friendly.mapError(\.stage), friendly)
            expectNoDifference([names.marketing, names.defaultName], [.success("ABCDEFGHIJKLMNOPQR"), .success("MX")])
            #expect(names.type == .success(.known(.mouse)))
            #expect(names.maximum == 30)
        }
    }

    @Test func aWrongNameOffsetConfirmsNothingAndIsNotSentAgain() async throws {
        let fixture = DeviceFixture()
        let confirmed: Exchange = "11 FF 07 3t 00 41 42 43 44 45 46 47 48 49 4A 4B 4C 4D 4E 4F > 11 FF 07 3t 00"
        let limit = fixture.clock.now + .seconds(5)
        let (unconfirmed, remaining) = fixture.delaying("11 FF 07 3t 0F 50 > 11 FF 07 3t 00", by: .seconds(1), until: limit)
        let first: [Exchange] = ["11 FF 07 1t 0F > 11 FF 07 1t 0F A9", defaultName]
        try await Conversation(with: bluetoothMouse, namedMouse, first, names, [confirmed, unconfirmed], on: fixture).mouse { mouse in
            let current = try await mouse.read(HIDPP.names, until: deadline)
            let edit = try await fixture.elapsing(remaining) { try await mouse.write(HIDPP.friendlyName, "ABCDEFGHIJKLMNOP", expecting: current, until: limit) }
            let attempt = try #require(edit.attempt)
            #expect(attempt.requested == "ABCDEFGHIJKLMNOP")
            #expect(attempt.stopped == .deadline)
            expectNoDifference(attempt.writes.map(\.storage), [.persistent, .persistent])
            #expect(attempt.writes[0].acknowledgment == .success(report("11 FF 07 31 00 @20")))
            #expect(attempt.writes[1].acknowledgment?.failure != nil)
            #expect(attempt.readback.failure == .deadline)
        }
    }

    @Test func resettingANameUsesItsOwnCommandAndReadback() async throws {
        let reset: [Exchange] = ["11 FF 07 4t > 11 FF 07 4t"]
        let after: [Exchange] = ["11 FF 07 0t > 11 FF 07 0t 02 1E 02", "11 FF 07 1t 00 > 11 FF 07 1t 00 4D 58", defaultName]
        try await Conversation(with: bluetoothMouse, namedMouse, ["11 FF 07 1t 0F > 11 FF 07 1t 0F A9", defaultName], names, reset, marketing, after).mouse { mouse in
            let (prior, now) = try await mouse.write(HIDPP.friendlyName, nil, expecting: mouse.read(HIDPP.names, until: deadline), until: deadline).confirmed([HIDPP.Field.name])
            expectNoDifference([prior.friendly, now.friendly], [.success("AAAAAAAAAAAAAAé"), .success("MX")])
        }
    }

    // --- [HOSTS]

    @Test func everyHostPositionSurvivesOneRefusedRow() async throws {
        try await Conversation(with: bluetoothMouse, directMouse, hosts()).mouse { mouse in
            let table = try await mouse.read(HIDPP.hosts, until: deadline)
            expectNoDifference([table.count, table.current, table.flags], [3, 0, 1])
            #expect(try table.software.get() == wire("47 00 12"))
            #expect(table.announcements == .success(1))
            expectNoDifference(table.hosts.map(\.index), [0, 1, 2])
            #expect(table.hosts[1].details.failure?.stage == .refused(report("11 FF FF 0B 11 02 @20")))
            #expect(try table.hosts[1].os?.get().kind == .known(.unknown))
            #expect(table.hosts[0].availability == .current)
            let refusal = try #require(table.hosts[1].details.failure)
            #expect(table.hosts[1].availability == .unavailable(refusal))
            let third = table.hosts[2]
            #expect(third.availability == .paired)
            let details = try third.details.get()
            #expect(details.paired == true)
            expectNoDifference([details.bus.rawValue, details.pageCount, details.nameLength, details.maximum], [4, 2, 15, 28])
            #expect(third.name == .success("AAAAAAAAAAAAAé"))
            expectNoDifference(try third.pages.map { page in try page.get().body }, [wire("00 01 02 03 04 05 06 07 08 09 0A 0B 0C 0D"), wire("10 11 12 13 14 15 16 17 18 19 1A 1B 1C 1D")])
            let system = try #require(try third.os?.get())
            #expect(system.kind == .known(.macOS))
            expectNoDifference([UInt16(system.major), system.minor, system.patch], [27, 3, 1])
        }
    }

    @Test func switchingSubmitsOnceAndInfersNoArrivalFromLaterNotices() async throws {
        let command: [Exchange] = [hostCount, hostInformation, thirdHost, "11 FF 0A 1t 02 00 00"]
        let conversation = Conversation(with: bluetoothMouse, directMouse, hosts(), command)
        try await conversation.mouse(observing: allReports) { mouse in
            let third = try await mouse.read(HIDPP.hosts, until: deadline).hosts[2]
            let submission = try await mouse.switchHost(to: third, until: deadline)
            #expect(submission.target == third.target)
            #expect(submission.operation == .send)
            ["11 FF 0A 00 00 02", "11 FF 04 00 01 00 01"].forEach { notice in mouse.connection.deliver(notice) }
            let events = try await Array(mouse.connection.events().prefix(conversation.count + 1))
            let notices = events.compactMap(\.notification)
            try #require(notices.count == 2)
            let ordered = if case (.hostRequest(from: 0, to: 2), .wireless(status: 1, request: 0, reason: 1)) = (notices[0].kind, notices[1].kind) { true } else { false }
            #expect(ordered)
        }
    }

    @Test func losingTheOriginalLinkDuringSubmissionDoesNotClaimTheNewHost() async throws {
        let change = Exchange("11 FF 0A 1t 02 00 00").then { connection, _ in connection.deliver("11 FF 04 00 01 00 01") }
        let conversation = Conversation(with: bluetoothMouse, directMouse, hosts(), [hostCount, hostInformation, thirdHost, change])
        try await conversation.mouse(observing: allReports) { mouse in
            let third = try await mouse.read(HIDPP.hosts, until: deadline).hosts[2]
            let table = try await mouse.switchHost(to: third, timeout: .seconds(1))
            #expect(table == nil)
        }
    }

    @Test func aReplayedHostPageCannotFillTheNextPosition() async throws {
        let rows = try await Conversation(with: bluetoothMouse, directMouse, hosts(lastPage: "40")).mouse { mouse in try await mouse.read(HIDPP.hosts, until: deadline).hosts }
        #expect(try rows[2].pages[0].get().index == 0)
        #expect(rows[2].pages[1].failure == .unexpectedReply(report("11 FF 0B 21 02 40 10 11 12 13 14 15 16 17 18 19 1A 1B 1C 1D")))
        #expect(rows[2].name == .success("AAAAAAAAAAAAAé"))
    }

    @Test func disagreeingHostTablesAuthorizeNoSwitch() async throws {
        let disagreeing: Exchange = "11 FF 0B 0t > 11 FF 0B 0t 03 08 04 01"
        let fourth: [Exchange] = ["11 FF 0B 1t 03 > 11 FF 0B 1t 03 01 04 00 00 1C", "11 FF 0B 7t 03 > 11 FF 0B 7t 03 00"]
        let fresh: [Exchange] = [hostCount, disagreeing, thirdHost]
        try await Conversation(with: bluetoothMouse, directMouse, hosts(information: disagreeing), fourth, fresh).mouse { mouse in
            let table = try await mouse.read(HIDPP.hosts, until: deadline)
            let information = try table.information.get()
            expectNoDifference([table.count, information.count, table.current, information.current], [3, 4, 0, 1])
            #expect(table.hosts[3].availability == .unavailable(.unsupportedRoute))
            await #expect(throws: DeviceError.unsupportedRoute) { try await mouse.switchHost(to: table.hosts[3], until: deadline) }
            await #expect(throws: DeviceError.conflict) { try await mouse.switchHost(to: table.hosts[2], until: deadline) }
        }
    }

    @Test func shorteningAHostNameZeroFillsItsMaximumLength() async throws {
        let write: [Exchange] = ["11 FF 0B 4t 02 00 5A > 11 FF 0B 4t 02 00", "11 FF 0B 4t 02 0E > 11 FF 0B 4t 02 0E"]
        let shortened: [Exchange] = [hostInformation, "11 FF 0B 1t 02 > 11 FF 0B 1t 02 01 04 02 01 1C"] + thirdHostDetails().prefix(3) + ["11 FF 0B 3t 02 00 > 11 FF 0B 3t 02 00 5A"]
        try await Conversation(with: bluetoothMouse, directMouse, hosts(), [hostInformation, thirdHost], thirdHostDetails(), write, shortened).mouse { mouse in
            let third = try await mouse.read(HIDPP.hosts, until: deadline).hosts[2]
            let edit = try await mouse.write(HIDPP.hostName, "Z", expecting: third, until: deadline)
            let (prior, now) = try edit.confirmed([HIDPP.Field.hostName(2)], [HIDPP.Field.hostName(2)])
            expectNoDifference([prior.name, now.name], [.success("AAAAAAAAAAAAAé"), .success("Z")])
        }
    }

    // --- [WHEELS]

    @Test func aNoticeIsDecodedOnlyUntaggedAndAfterItsIndexIsKnown() async throws {
        try await Conversation(with: bluetoothMouse, directMouse, [feature("21 21", at: "0F", version: "01"), feature("21 10", at: "0E")]).mouse(observing: allReports) { mouse in
            mouse.connection.deliver("11 FF 0F 10")
            _ = try await mouse.read(HIDPP.feature(0x2121), until: deadline)
            _ = try await mouse.read(HIDPP.feature(0x2110), until: deadline)
            ["11 FF 0F 28", "11 FF 0E 19 01 04", "11 FF 0F 10"].forEach { packet in mouse.connection.deliver(packet) }
            let events = try await Array(mouse.connection.events().prefix(8))
            expectNoDifference(events.map(\.ordinal), Array(1...8))
            expectNoDifference(events.filter { event in event.notification != nil }.map(\.ordinal), [8])
            #expect(events[2].packet == wire("11 FF 0F 10 @20"))
        }
    }

    @Test(arguments: wheelLayouts) func movementReadsOnlyTheDemonstratedAxesWithTheHardwareSign(layout: HIDPP.Wheel.Layout, horizontal: [Int16?]) async throws {
        try await Conversation(with: bluetoothMouse, directMouse, [feature("21 21", at: "0F")], wheel("07")).mouse(observing: allReports) { mouse in
            let wheel = try await mouse.read(HIDPP.highResolutionWheel(layout: layout), until: deadline)
            expectNoDifference([wheel.diverted, wheel.highResolution, wheel.inverted], [true, true, true])
            expectNoDifference([wheel.multiplier, wheel.ratchetsPerTurn, wheel.diameterMillimeters], [15, 24, 24])
            ["11 FF 0F 00 13 00 78 FF FE", "11 FF 0F 00 1F FF FE 00 03"].forEach { packet in mouse.connection.deliver(packet) }
            let events = try await Array(mouse.connection.events().prefix(8))
            let movements = events.compactMap { $0.notification?.kind.wheel }
            expectNoDifference(movements.map { $0.report.wireBytes }, [wire("11 FF 0F 00 13 00 78 FF FE @20"), wire("11 FF 0F 00 1F FF FE 00 03 @20")])
            expectNoDifference(movements.map(\.vertical), [120, -2])
            expectNoDifference(movements.map(\.horizontal), horizontal)
            expectNoDifference(movements.map(\.periods), [.exact(3), .atLeast(15)])
            expectNoDifference(movements.map(\.highResolution), [true, true])
        }
    }

    @Test func enablingHighResolutionKeepsUnknownModeBits() async throws {
        let edit: [Exchange] = ["11 FF 0F 2t 0B 04 07 > 11 FF 0F 2t 0B 04 07"]
        try await Conversation(with: bluetoothMouse, directMouse, [feature("21 21", at: "0F", version: "01")], wheel("09 04 07"), wheel("09 04 07"), edit, wheel("0B 04 07")).mouse { mouse in
            let reading = try await mouse.read(HIDPP.highResolutionWheel(layout: .twoAxis), until: deadline)
            let (prior, now) = try await mouse.write(HIDPP.wheelMode, .init(highResolution: true), expecting: reading, until: deadline).confirmed([HIDPP.Field.highResolution])
            expectNoDifference([prior.highResolution, now.highResolution, now.diverted], [false, true, true])
            #expect(now.layout == .twoAxis)
        }
    }

    @Test(arguments: thumbwheelTimings) func thumbwheelMotionReadsOnlyAdvertisedStatusAndTiming(flags: String, unit: String, elapsed: Duration?) async throws {
        let read: [Exchange] = [feature("21 50", at: "10"), "11 FF 10 0t > 11 FF 10 0t 00 12 00 78 00 \(flags) \(unit)", "11 FF 10 1t > 11 FF 10 1t 01"]
        try await Conversation(with: bluetoothMouse, directMouse, read).mouse(observing: allReports) { mouse in
            let wheel = try await mouse.read(HIDPP.thumbwheel, until: deadline)
            expectNoDifference([wheel.nativeCountsPerTurn, wheel.divertedCountsPerTurn], [18, 120])
            expectNoDifference([wheel.diverted, wheel.inverted], [true, false])
            mouse.connection.deliver("11 FF 10 00 FF FE 00 05 03 0A")
            let movements = try await Array(mouse.connection.events().prefix(6)).compactMap { event -> HIDPP.Thumbwheel.Movement? in
                if case .thumbwheel(let movement)? = event.notification?.kind { movement } else { nil }
            }
            let movement = try #require(movements.first)
            #expect(movement.rotation == -2)
            #expect(movement.ticks == 5)
            #expect(movement.elapsed == elapsed)
            #expect(movement.phase.known == .stop)
            expectNoDifference([movement.touch, movement.proximity, movement.tap], [true, false, true])
        }
    }

    // --- [SMARTSHIFT]

    @Test(arguments: shifts) func aThresholdWriteOmitsOtherFieldsAndRereadsBothThresholds(
        change: HIDPP.SmartShift.Change, request: String, state: String, fields: [HIDPP.Field], active: HIDPP.SmartShift.Threshold, stored: HIDPP.SmartShift.Threshold
    ) async throws {
        let original: Exchange = "11 FF 0E 0t > 11 FF 0E 0t 02 0C 0C"
        let edit: [Exchange] = [original, original, "11 FF 0E 1t \(request) > 11 FF 0E 1t", "11 FF 0E 0t > 11 FF 0E 0t \(state)"]
        try await Conversation(with: bluetoothMouse, directMouse, [feature("21 11", at: "00"), feature("21 10", at: "0E")], edit).mouse { mouse in
            let reading = try await mouse.read(HIDPP.smartShift, until: deadline)
            let (prior, now) = try await mouse.write(HIDPP.smartShiftSettings, change, expecting: reading, until: deadline).confirmed(fields)
            #expect(prior.mode == .ratchet)
            #expect(prior.active == .quarterTurnsPerSecond(12))
            #expect(now.active == active)
            #expect(now.stored == stored)
        }
    }

    @Test func thresholdSpeedsPassFiftyQuarterTurnsAndNeverHasNone() {
        let thresholds: [HIDPP.SmartShift.Threshold] = [.quarterTurnsPerSecond(12), .quarterTurnsPerSecond(51), .never]
        expectNoDifference(thresholds.map(\.turnsPerSecond), [3, 12.75, nil])
    }

    @Test func aShortCapabilityReplySuppliesNoTorqueLimits() async throws {
        let read: [Exchange] = ["10 FF 00 0t 21 11 > 10 FF 00 0t 1B 00 01", "10 FF 1B 0t > 10 FF 1B 0t 01 0C 32"]
        try await Conversation(with: usbMouse(), shortMouse, read).mouse { mouse in
            let error = await #expect(throws: DeviceError.self) { try await mouse.read(HIDPP.smartShift, until: deadline) }
            #expect(error?[case: \.malformed]?.0 == wire("10 FF 1B 01 01 0C 32"))
        }
    }

    @Test(arguments: [("00", UInt8(50)), ("01", 0), ("01", 101)]) func torqueNeedsItsCapabilityAndARealPercentage(flags: String, percentage: UInt8) async throws {
        let entry = feature("21 11", at: "1B", version: "01")
        try await Conversation(with: bluetoothMouse, directMouse, [entry], torque("19", flags: flags), torque("19", flags: flags)).mouse { mouse in
            let reading = try await mouse.read(HIDPP.smartShift, until: deadline)
            await #expect(throws: DeviceError.unsupportedReport) { try await mouse.write(HIDPP.smartShiftSettings, .init(torque: percentage), expecting: reading, until: deadline) }
        }
    }

    @Test func enhancedTorqueNeverOverwritesTheStoredThreshold() async throws {
        let edit: [Exchange] = ["11 FF 1B 2t 00 00 32 > 11 FF 1B 2t"]
        try await Conversation(with: bluetoothMouse, directMouse, [feature("21 11", at: "1B", version: "01")], torque("19"), torque("19"), edit, torque("32")).mouse { mouse in
            let reading = try await mouse.read(HIDPP.smartShift, until: deadline)
            let (prior, now) = try await mouse.write(HIDPP.smartShiftSettings, .init(torque: 50), expecting: reading, until: deadline).confirmed([HIDPP.Field.torque])
            expectNoDifference([prior.torque, now.torque, prior.defaultTorque, prior.maximumGramForce], [25, 50, 50, 100])
            #expect(now.stored == .quarterTurnsPerSecond(12))
        }
    }
}
