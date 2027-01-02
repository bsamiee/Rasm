internal import AsyncAlgorithms
internal import Concurrency
internal import CoreHID
internal import CustomDump
internal import Encoding
internal import Foundation
internal import Synchronization
internal import Testing

@testable internal import HIDDevices

// --- [FIXTURES] ------------------------------------------------------------------------

private let secondRefused: Exchange = "10 FF 83 B5 21 > 10 FF 8F 83 B5 08"
private let removal = report("10 FF 80 B2 03 02 @7", .output)
private let boltNames: [(length: String, name: Result<String, DeviceError>)] = [("03", .success("MX3")), ("0E", .failure(.malformed(wire("11 FF 83 B5 62 01 0E 4D 58 33 @20"), offset: 7)))]
private let replacedLookups: [[Exchange]] = [["10 FF 83 B5 21 > \(secondOnline) | 11 FF 83 B5 21 05 08 40 82 00 00 02"], [secondRefused, "10 02 00 1t 00 00 nn > \(secondOnline) | 10 02 8F 00 1t 08"]]

private let unconfirmedPings: [(ping: Exchange, occupancy: HIDPP.Slot.Occupancy, link: HIDPP.Slot.Link)] = [
    ("10 02 00 1t 00 00 nn > 10 02 8F 00 1t 08", .unpaired, .unknown), ("10 02 00 1t 00 00 nn > 10 02 8F 00 1t 09", .unknown, .offline),
    ("10 02 00 1t 00 00 nn > 10 02 8F 00 1t 07", .unknown, .unknown), (Exchange("10 02 00 1t 00 00 nn").failing(with: .coreHID(.timeout)), .unknown, .unknown)
]

private let replacedOccupants: [[Exchange]] = [[secondPairing[0], "10 FF 83 B5 31 > 11 FF 83 B5 31 AA BB CC DE 12 34 56 78 A2"], secondPairing.prefix(2) + unitEvidence(2, unit: 3)]

private func links(in events: [HIDConnection.Event]) -> [(position: UInt8, state: HIDPP.Slot.Link, productID: UInt16?)] {
    events.compactMap { event in if case .link(let position, let state, let product)? = event.notification?.kind { (position, state, product) } else { nil } }
}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.timeLimit(.minutes(1))) struct ReceiverTests {

    // --- [SLOTS]

    @Test func unifyingReadsOneBasedSlotsWithTheirOwnPairings() async throws {
        try await Conversation(with: unifying, unifyingSlots).receiver { receiver in
            #expect(receiver.kind == .unifying)
            #expect(receiver.serial == wire("12 34 56 78"))
            let slots = try await receiver.slots(until: deadline)
            expectNoDifference(slots.map(\.position), [1, 2])
            expectNoDifference(slots.map(\.target.position), [1, 2])
            expectNoDifference(slots.map(\.occupancy), [.paired, .paired])
            expectNoDifference(slots.map(\.name), [.success("MX2"), .success("MX3")])
            let pairing = HIDPP.Pairing(productID: 0x4082, kind: 2, destination: 5, interval: 8, serial: wire("AA BB CC DD"), reportTypes: wire("12 34 56 78"), switchPosition: 2)
            expectNoDifference(slots[1].pairing, .success(pairing))
        }
    }

    @Test(arguments: ["00", "07", "FF"]) func aCapacityOutsideUnifyingIsNotGuessed(capacity: String) async throws {
        await #expect(throws: DeviceError.unsupportedRoute) {
            try await Conversation(with: unifying, ["10 FF 83 B5 03 > 11 FF 83 B5 03 01 02 03 04 00 \(capacity)"]).receiver { receiver in receiver.capacity }
        }
    }

    @Test(arguments: boltNames) func boltReadsLittleEndianProductsAndBoundsItsNameSegment(length: String, name: Result<String, DeviceError>) async throws {
        let script: [Exchange] = [
            "10 FF 83 FB > 11 FF 83 FB 12 34 56 78", "10 FF 83 B5 51 > 10 FF 8F 83 B5 08", "10 FF 83 B5 52 > 11 FF 83 B5 52 02 82 40 AA BB CC DD",
            "10 FF 83 B5 62 01 > 11 FF 83 B5 62 01 \(length) 4D 58 33"
        ]
        let holes = (0x53...0x56).map { number in Exchange("10 FF 83 B5 \(String(number, radix: 16)) > 10 FF 8F 83 B5 08") }
        try await Conversation(with: usbMouse(0xC548), script, holes).receiver { receiver in
            let slots = try await receiver.slots(until: deadline)
            expectNoDifference(slots.map(\.occupancy), [.unknown, .paired, .unknown, .unknown, .unknown, .unknown])
            let pairing = HIDPP.Pairing(productID: 0x4082, kind: 2, destination: nil, interval: nil, serial: wire("AA BB CC DD"), reportTypes: nil, switchPosition: nil)
            expectNoDifference(slots[1].pairing, .success(pairing))
            expectNoDifference(slots[1].name, name)
        }
    }

    @Test func aNameLongerThanItsReplyFailsBesideItsPairing() async throws {
        let overlong: Exchange = "10 FF 83 B5 41 > 11 FF 83 B5 41 0F 4D 58 33"
        let slots = try await Conversation(with: unifying, unifyingSlots.dropLast(), [overlong]).receiver { receiver in try await receiver.slots(until: deadline) }
        expectNoDifference(slots[1].name, .failure(.malformed(wire("11 FF 83 B5 41 0F 4D 58 33 @20"), offset: 6)))
        #expect(try slots[1].pairing.get().productID == 0x4082)
    }

    @Test(arguments: unconfirmedPings) func onlyTheDownstreamInvalidDeviceErrorEstablishesAHole(ping: Exchange, occupancy: HIDPP.Slot.Occupancy, link: HIDPP.Slot.Link) async throws {
        let slots = try await Conversation(with: unifying, [receiverInformation], firstPairing, [secondRefused, ping]).receiver { receiver in try await receiver.slots(until: deadline) }
        #expect(slots[1].occupancy == occupancy)
        #expect(slots[1].link == link)
        #expect(slots[1].name == nil)
        expectNoDifference(slots[1].pairing, .failure(.refused(report("10 FF 8F 83 B5 08 @7"))))
        #expect(slots[1].ping?.failure != nil)
    }

    @Test func aLegacyRootRefusalAttemptsNoFeatureDirectory() async throws {
        try await Conversation(with: usbMouse(), ["10 FF 00 1t 00 00 nn > 10 FF 8F 00 1t 01"]).mouse { mouse in
            #expect(mouse.version == HIDPP.Version(address: 0xFF, protocolNumber: 1, software: 0, isLegacy: true))
            #expect(mouse.wirelessStatus == .success(nil))
            await #expect(throws: DeviceError.unsupportedRoute) { try await mouse.read(HIDPP.feature(0x2201), until: deadline) }
        }
    }

    // --- [GENERATIONS]

    @Test(arguments: ["12 34 56 79 00 02", "12 34 56 78 00 03"]) func aChangedSerialOrCapacityRetiresTheReceiverAndItsSlots(information: String) async throws {
        try await Conversation(with: unifying, unifyingSlots, ["10 FF 83 B5 03 > 11 FF 83 B5 03 \(information)"]).receiver { receiver in
            let slots = try await receiver.slots(until: deadline)
            let first = try #require(slots.first)
            await #expect(throws: DeviceError.conflict) { try await receiver.connection.hidpp(until: deadline) }
            await #expect(throws: DeviceError.staleTarget) { try await receiver.slots(until: deadline) }
            await #expect(throws: DeviceError.staleTarget) { try await receiver.device(in: first, until: deadline) }
        }
    }

    @Test func linkNoticesEndAGenerationWithoutEstablishingAHole() async throws {
        try await Conversation(with: unifying, unifyingSlots).receiver(observing: allReports) { receiver in
            let slots = try await receiver.slots(until: deadline)
            [secondOffline, secondGone].forEach { notice in receiver.connection.deliver(notice) }
            await #expect(throws: DeviceError.staleTarget) { try await receiver.device(in: slots[1], until: deadline) }
            let events = try await Array(receiver.connection.events().prefix(9))
            let changes = links(in: events)
            expectNoDifference(changes.map(\.position), [2, 2])
            expectNoDifference(changes.map(\.state), [.offline, .unknown])
            expectNoDifference(changes.map(\.productID), [0x4082, nil])
            expectNoDifference(events.compactMap(\.notification?.target), [receiver.target, receiver.target])
        }
    }

    @Test(arguments: replacedLookups) func aReplacementDuringLookupRejectsTheLateRowAndSparesItsNeighbor(changing: [Exchange]) async throws {
        try await Conversation(with: unifying, [receiverInformation], firstPairing, changing, reach(1)).receiver { receiver in
            let slots = try await receiver.slots(until: deadline)
            expectNoDifference(slots[1].pairing, .failure(.staleTarget))
            #expect(slots[1].occupancy == .unknown)
            #expect(slots[1].name == nil)
            await receiver.connection.queue.drain()
            let first = try await receiver.device(in: slots[0], until: deadline)
            #expect(first.target.position == 1)
            await #expect(throws: DeviceError.staleTarget) { try await receiver.device(in: slots[1], until: deadline) }
        }
    }

    @Test func anEqualProductInAReplacedSlotNeedsItsOwnFeatureLookup() async throws {
        let (before, after): (Exchange, Exchange) = ("10 02 00 0t 22 01 > 10 02 00 0t 0D 00 02", "10 02 00 0t 22 01 > 10 02 00 0t 17 00 02")
        try await Conversation(with: unifying, unifyingSlots, reach(2), [before], firstPairing, secondPairing, reach(2), [after]).receiver { receiver in
            let old = try await receiver.device(in: receiver.slots(until: deadline)[1], until: deadline)
            #expect(try await old.read(HIDPP.feature(0x2201), until: deadline)?.index == 0x0D)
            [secondGone, secondOnline].forEach { notice in receiver.connection.deliver(notice) }
            await #expect(throws: DeviceError.staleTarget) { try await old.read(HIDPP.feature(0x2201), until: deadline) }
            let replacement = try await receiver.device(in: receiver.slots(until: deadline)[1], until: deadline)
            #expect(try await replacement.read(HIDPP.feature(0x2201), until: deadline)?.index == 0x17)
            #expect(replacement.target != old.target)
        }
    }

    @Test(arguments: ["10 02 8F 00 1t 08", "10 02 00 1t 04 05 nn"]) func aLatePingCannotAnswerForTheReplacementAtItsAddress(late: String) async throws {
        let first = Mutex(Data())
        let lost = Exchange("10 02 00 1t 00 00 nn").then { connection, request in
            first.withLock { held in held = request }
            [secondGone, secondOnline].forEach { notice in connection.deliver(notice) }
        }
        let current = Exchange("10 02 00 1t 00 00 nn").then { connection, request in
            connection.deliver(late, answering: first.withLock(\.self))
            connection.deliver("10 02 00 1t 02 01 nn", answering: request)
        }
        let conversation = Conversation(
            with: unifying, unifyingSlots, reach(1), [lost], firstPairing, secondPairing, [current], Array(reach(2).dropFirst()), ["10 01 00 0t 22 01 > 10 01 00 0t 0D 00 02"])
        try await conversation.receiver { receiver in
            let slots = try await receiver.slots(until: deadline)
            let neighbor = try await receiver.device(in: slots[0], until: deadline)
            let error = await #expect(throws: DeviceError.self) { try await receiver.device(in: slots[1], until: deadline) }
            #expect(error?.stage == .staleTarget)
            await receiver.connection.queue.drain()
            let replacement = try await receiver.device(in: receiver.slots(until: deadline)[1], until: deadline)
            #expect(replacement.version == HIDPP.Version(address: 2, protocolNumber: 2, software: 1, isLegacy: false))
            #expect(try await neighbor.read(HIDPP.feature(0x2201), until: deadline)?.index == 0x0D)
        }
    }

    @Test(arguments: replacedOccupants) func freshEvidenceOfAnotherOccupantRetiresTheDirectoryBeforeAWrite(comparison: [Exchange]) async throws {
        try await Conversation(with: unifying, unifyingSlots, reach(1), reach(2), comparison).receiver { receiver in
            let slots = try await receiver.slots(until: deadline)
            let (first, second) = (try await receiver.device(in: slots[0], until: deadline), try await receiver.device(in: slots[1], until: deadline))
            await #expect(throws: DeviceError.staleTarget) { try await receiver.connection.send(removal, to: second.target, until: deadline) }
            await #expect(throws: DeviceError.staleTarget) { try await second.read(HIDPP.feature(0x1D4B), until: deadline) }
            #expect(try await first.read(HIDPP.feature(0x1D4B), until: deadline)?.index == 4)
        }
    }

    // --- [LATE_REPLIES]

    @Test func fifteenLostPingsBlockTheirSlotAcrossReopeningUntilAnAttributableError() async throws {
        let fixture = DeviceFixture()
        let lost = Exchange("10 02 00 1t 00 00 nn").failing(with: .coreHID(.timeout))
        try await Conversation(with: unifying, unifyingSlots, Array(repeating: lost, count: 15), on: fixture).receiver { receiver in
            let slot = try await receiver.slots(until: deadline)[1]
            await (1...15).async.forEach { _ in
                let error = await #expect(throws: DeviceError.self) { try await receiver.device(in: slot, until: deadline) }
                #expect(error?.stage == .coreHID(.timeout))
            }
        }
        let retried: Exchange = "10 02 00 13 00 00 nn > 10 02 00 13 02 01 nn"
        try await Conversation(with: unifying, unifyingSlots, reach(1), [retried], Array(reach(2).dropFirst()), on: fixture).receiver { receiver in
            let slots = try await receiver.slots(until: deadline)
            await #expect(throws: DeviceError.ambiguousReply) { try await receiver.device(in: slots[1], until: deadline) }
            #expect(try await receiver.device(in: slots[0], until: deadline).target.position == 1)
            receiver.connection.deliver("10 02 8F 00 13 08")
            #expect(try await receiver.device(in: slots[1], until: deadline).target.position == 2)
        }
    }

    @Test func aLostRegisterReadBlocksEverySubregisterSharingItsShortRefusal() async throws {
        let lost = Exchange("10 FF 83 B5 20").failing(with: .coreHID(.timeout))
        let pings: [Exchange] = ["10 01 00 1t 00 00 nn > 10 01 8F 00 1t 07", "10 02 00 1t 00 00 nn > 10 02 8F 00 1t 09"]
        try await Conversation(with: unifying, [receiverInformation, lost], pings, firstPairing, secondPairing).receiver { receiver in
            let uncertain = try await receiver.slots(until: deadline)
            expectNoDifference(uncertain.map(\.pairing), [.failure(.coreHID(.timeout)), .failure(.ambiguousReply)])
            #expect(uncertain[1].link == .offline)
            receiver.connection.deliver("10 FF 8F 83 B5 07")
            #expect(try await receiver.slots(until: deadline).map(\.occupancy) == [.paired, .paired])
        }
    }

    // --- [TARGETS]

    @Test func aHoleReadsItsOwnPositionOnlyUntilTheNextLinkNotice() async throws {
        let read = report("10 FF 83 B5 21 @7", .output)
        let unpaired: [Exchange] = [secondRefused, "10 02 00 1t 00 00 nn > 10 02 8F 00 1t 08", secondRefused]
        try await Conversation(with: unifying, [receiverInformation], firstPairing, unpaired).receiver { receiver in
            let hole = try await receiver.slots(until: deadline)[1]
            #expect(try await receiver.connection.send(read, to: hole.target, until: deadline).target == hole.target)
            receiver.connection.deliver(secondOnline)
            await #expect(throws: DeviceError.staleTarget) { try await receiver.connection.send(read, to: hole.target, until: deadline) }
        }
    }

    @Test func aRawRemovalNeedsTheCurrentOccupantItNames() async throws {
        let removed: Exchange = "10 FF 80 B2 03 02 > 10 FF 80 B2 03 02"
        let conversation = Conversation(with: unifying, unifyingSlots, reach(1), reach(2), firstPairing, secondPairing, reach(2), confirmSecond, [removed])
        try await conversation.receiver { receiver in
            let slots = try await receiver.slots(until: deadline)
            let (neighbor, expired) = (try await receiver.device(in: slots[0], until: deadline), try await receiver.device(in: slots[1], until: deadline))
            [secondGone, secondOnline].forEach { notice in receiver.connection.deliver(notice) }
            let hole = try await receiver.slots(until: deadline)[1]
            await [hole.target, expired.target, nil, neighbor.target].async.forEach { target in
                await #expect(throws: DeviceError.staleTarget) { try await receiver.connection.send(removal, to: target, until: deadline) }
            }
            let occupant = try await receiver.device(in: hole, until: deadline)
            #expect(try await receiver.connection.send(removal, to: occupant.target, until: deadline).target == occupant.target)
        }
    }

    @Test func aReplacementBetweenPromotionAndAdmissionStopsTheWriteAlone() async throws {
        let notices = [Data(removal.wireBytes): [secondGone, secondOnline]]
        let lookup: Exchange = "10 01 00 0t 22 01 > 10 01 00 0t 0D 00 02"
        let conversation = Conversation(with: unifying, unifyingSlots, reach(1), reach(2), confirmSecond, [lookup]) { connection, report in
            notices[Data(report.wireBytes), default: []].forEach { notice in connection.deliver(notice) }
        }
        try await conversation.receiver { receiver in
            let slots = try await receiver.slots(until: deadline)
            let (neighbor, old) = (try await receiver.device(in: slots[0], until: deadline), try await receiver.device(in: slots[1], until: deadline))
            await #expect(throws: DeviceError.staleTarget) { try await receiver.connection.send(removal, to: old.target, until: deadline) }
            await receiver.connection.queue.drain()
            #expect(try await neighbor.read(HIDPP.feature(0x2201), until: deadline)?.index == 0x0D)
        }
    }

    @Test func linkObservationMergesItsBitsAndRestoresThemAroundOutsideChanges() async throws {
        let install: [Exchange] = [
            "10 FF 81 00 > 10 FF 81 00 A0 20 04", "10 FF 80 00 A0 29 04 > \(secondOnline) | 10 FF 80 00 A0 29 04", "10 FF 81 00 > 10 FF 81 00 A0 29 04", "10 FF 80 02 02 > 10 FF 80 02 02"
        ]
        let restore: [Exchange] = [
            "10 FF 81 00 > 10 FF 81 00 F0 69 05", "10 FF 80 00 F0 61 05 > 10 FF 80 00 F0 61 05", "10 FF 81 00 > 10 FF 81 00 F0 61 05", "10 FF 81 00 > 10 FF 81 00 F0 61 05",
            "10 FF 80 00 F0 60 05 > 10 FF 80 00 F0 60 05", "10 FF 81 00 > 10 FF 81 00 F0 60 05"
        ]
        let removed: Exchange = "10 FF 80 B2 03 02 > 10 FF 80 B2 03 02"
        let conversation = Conversation(with: unifying, [receiverInformation], install, firstPairing, secondPairing, Array(reach(2).prefix(2)), [removed], restore)
        try await conversation.receiver(observing: allReports) { receiver in
            let events = try receiver.connection.events()
            try await receiver.observeLinks(until: deadline, restorationTimeout: .seconds(2))
            await #expect(throws: DeviceError.busy) { try await receiver.observeLinks(until: deadline, restorationTimeout: .seconds(7)) }
            let slot = try await receiver.slots(until: deadline)[1]
            #expect(slot.link == .online)
            let mouse = try await receiver.device(in: slot, until: deadline)
            _ = try await receiver.connection.send(removal, to: mouse.target, until: deadline)
            let setup = try await Array(events.prefix(6))
            let changes = links(in: setup)
            expectNoDifference(changes.map(\.position), [2])
            expectNoDifference(changes.map(\.state), [.online])
            expectNoDifference(changes.map(\.productID), [0x4082])
        }
        expectNoDifference(conversation.budgets.suffix(6), ArraySlice(repeating: .seconds(2), count: 6))
    }
}
