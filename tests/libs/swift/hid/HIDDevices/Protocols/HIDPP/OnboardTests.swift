internal import CustomDump
internal import Encoding
internal import Foundation
internal import Testing

@testable internal import HIDDevices

// --- [FIXTURES] ------------------------------------------------------------------------

private let memory = directMouse + [feature("81 00", at: "12", version: "01")]
private let buttons = String(repeating: "80 00 FF FF 90 0A FF 00 80 02 04 54 ", count: 5) + "80 00 FF FF"
private let capturedSector = wire("01 01 02 90 01 80 03 00 07 00 14 00 28 FF FF FF FF FF @32 \(buttons) \(erased(64)) 54 00 45 00 37 00 @208 0A 01 02 03 00 50 04 07 00 00 00 \(erased(34)) 7C 81")
private let storedSector = edited([3: "20 03", 32: "80 02 02 04", 253: "8F 34"])
private let outsideSector = edited([239: "FE", 253: "07 E0"])

private let edits: [HIDPP.Profile.Change] = [.resolution(index: 0, dpi: 800), .button(index: 0, shifted: false, assignment: .keyboard(modifiers: 2, key: 4))]
private let acceptedChanges: [[HIDPP.Profile.Change]] = [[.name("ABCDEFGHIJKLMNOPQRSTUV🖱")], [.defaultDPIIndex(4), .resolution(index: 4, dpi: 800), .shiftedDPIIndex(3)]]
private let missingEntries: [(index: UInt8, entries: String)] = [(2, "00 02 01 00 00 02 01 00 FF FF"), (0, "00 01 00 00 00 02 01 00 FF FF")]

private let refusedChanges: [(changes: [HIDPP.Profile.Change], issues: [HIDPP.Profile.Issue])] = [
    (
        [
            .button(index: 3, shifted: false, assignment: .mouse(4)), .button(index: 3, shifted: false, assignment: .consumer(0x0224)), .button(index: 2, shifted: true, assignment: .mouse(2)),
            .name("ABCDEFGHIJKLMNOPQRSTUVW🖱")
        ], [.conflict(0, 1), .unsupported(2), .invalid(3)]
    ), ([.name("Café"), .name("Cafe\u{301}")], [.conflict(0, 1)]),
    ([.name("A\0B"), .reportInterval(0), .shiftedDPIIndex(5), .resolution(index: 2, dpi: 0)], [.invalid(0), .invalid(1), .invalid(2), .invalid(3)])
]

private let refusedStores: [(index: UInt8, prior: [Exchange], live: [Exchange], error: DeviceError)] = [
    (2, profile(in: onboard(mode: "02")), [], .unsupportedRoute),
    (16, onboard(selected: "10", entries: "00 10 01 00 FF FF") + unit() + blocks(capturedSector, of: "00 10"), [], .profile([.image(slot: 16)])),
    (2, profile(), profile(in: onboard(entries: "00 01 01 00 00 02 01 00 FF FF")), .conflict), (2, profile(), profile(outsideSector), .conflict),
    (2, profile(), profile(edited([253: "81 7C"])), .profile([.image(slot: 2)])), (2, profile(), onboard() + unit("79"), .staleTarget)
]

private func erased(_ count: Int) -> String { Array(repeating: "FF", count: count).joined(separator: " ") }

private func edited(_ edits: KeyValuePairs<Int, String>) -> Data {
    edits.reduce(into: capturedSector) { sector, edit in
        let bytes = wire(edit.value)
        sector.replaceSubrange(edit.key..<(edit.key + bytes.count), with: bytes)
    }
}

private func onboard(mode: String = "01", selected: String = "02", layout: String = "0A", entries: String = "00 01 00 00 00 02 01 00 FF FF") -> [Exchange] {
    ["11 FF 12 0t > 11 FF 12 0t 01 03 01 05 01 0B 10 00 FF \(layout) 04", "11 FF 12 2t > 11 FF 12 2t \(mode)", "11 FF 12 4t > 11 FF 12 4t 00 \(selected) 00", "11 FF 12 5t > 11 FF 12 5t \(entries)"]
}

private func unit(_ last: String = "78") -> [Exchange] { ["11 FF 00 0t 00 03 > 11 FF 00 0t 02 00 04", "11 FF 02 0t > 11 FF 02 0t 03 12 34 56 \(last) 00 0D 12 34 56 78 9A BC 07 01 00"] }

private func block(_ bytes: Data) -> String { bytes.prefix(16).map { byte in String(byte, radix: 16) }.joined(separator: " ") }

private func blocks(_ image: Data, of sector: String = "00 02") -> [Exchange] {
    let last = image.count - 16
    return (Array(stride(from: 0, to: last, by: 16)) + [last]).map { offset in "11 FF 12 5t \(sector) 00 \(String(offset, radix: 16)) > 11 FF 12 5t \(block(image.dropFirst(offset)))" }
}

private func profile(_ image: Data = capturedSector, in state: [Exchange] = onboard()) -> [Exchange] { state + unit() + blocks(image) }
private func chunks(_ image: Data) -> [String] { stride(from: 0, to: image.count, by: 16).map { offset in "11 FF 12 7t \(block(image.dropFirst(offset)))" } }

private func dpiIndex(_ index: String) -> Exchange { "11 FF 12 Bt > 11 FF 12 Bt \(index)" }

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.timeLimit(.minutes(1))) struct OnboardTests {

    // --- [SECTORS]

    @Test func theChecksumMatchesThePublishedVector() { #expect(HIDPP.Profile.checksum(Data("123456789".utf8)) == 0x29B1) }

    @Test func aFullSectorEndsInAnOverlappingReadAndKeepsEveryByte() async throws {
        try await Conversation(with: bluetoothMouse, memory, profile()).mouse { mouse in
            let slot = try await mouse.read(HIDPP.profile(at: 2), until: deadline)
            expectNoDifference(slot.image, capturedSector)
            #expect([UInt16(slot.index), slot.sector] == [2, 2])
            #expect(slot.unit?.id == wire("12 34 56 78"))
            #expect(!slot.isFactory)
            let state = slot.onboard
            #expect([state.memoryModel, state.profileFormat, state.macroFormat, state.profileCount, state.factoryCount, state.buttonCount, state.sectorCount] == [1, 3, 1, 5, 1, 11, 16])
            #expect(state.sectorSize == 255)
            #expect(state.mechanicalLayout == 0x0A)
            #expect(state.mode == .onboard)
            #expect(state.index == 2)
            #expect(state.entries == .success([.init(sector: 1, status: 0, reserved: 0), .init(sector: 2, status: 1, reserved: 0)]))
        }
    }

    @Test func aDisagreeingOverlapFailsWithAValidChecksumBehindIt() async throws {
        let read = Array(blocks(capturedSector).dropLast()) + blocks(outsideSector).suffix(1)
        try await Conversation(with: bluetoothMouse, memory, onboard(), unit(), read).mouse { mouse in
            await #expect(throws: DeviceError.conflict) { try await mouse.read(HIDPP.profile(at: 2), until: deadline) }
        }
    }

    // --- [DIRECTORY]

    @Test func aFailedUserDirectoryIsNotAnEmptyOne() async throws {
        try await Conversation(with: bluetoothMouse, memory, onboard().dropLast(), ["11 FF 12 5t > 11 FF FF 12 5t 07"]).mouse { mouse in
            let state = try await mouse.read(HIDPP.onboardProfiles, until: deadline)
            #expect(!state.isFactory)
            #expect(state.index == nil)
            #expect(state.rawSelection == wire("00 02 @16"))
            #expect(state.entries.mapError(\.stage) == .failure(.refused(report("11 FF FF 12 51 07 @20"))))
        }
    }

    @Test func onlyAnEmptyUserDirectoryReadsTheFactoryImageWhichStoresNothing() async throws {
        let factory = onboard(entries: "FF FF 00 00 00 02 01 00") + ["11 FF 12 5t 01 00 > 11 FF 12 5t 01 02 01 00"] + unit() + blocks(capturedSector, of: "01 02")
        try await Conversation(with: bluetoothMouse, memory, factory).mouse { mouse in
            let slot = try await mouse.read(HIDPP.profile(at: 2), until: deadline)
            #expect(slot.isFactory)
            #expect(slot.sector == 0x0102)
            await #expect(throws: DeviceError.profile([.image(slot: 2)])) { try await mouse.write(HIDPP.profileImage, edits, expecting: slot, until: deadline) }
        }
    }

    @Test(arguments: missingEntries) func anIndexNeedsOneNonzeroDirectoryEntry(index: UInt8, entries: String) async throws {
        try await Conversation(with: bluetoothMouse, memory, onboard(entries: entries)).mouse { mouse in
            await #expect(throws: DeviceError.unsupportedRoute) { try await mouse.read(HIDPP.profile(at: index), until: deadline) }
        }
    }

    // --- [STORAGE]

    @Test(arguments: refusedChanges) func everyOffendingChangeIsReportedBeforeAnyWrite(changes: [HIDPP.Profile.Change], issues: [HIDPP.Profile.Issue]) async throws {
        try await Conversation(with: bluetoothMouse, memory, profile(in: onboard(layout: "08"))).mouse { mouse in
            let slot = try await mouse.read(HIDPP.profile(at: 2), until: deadline)
            expectNoDifference(slot.fit(changes), issues)
            await #expect(throws: DeviceError.profile(issues)) { try await mouse.write(HIDPP.profileImage, changes, expecting: slot, until: deadline) }
        }
    }

    @Test(arguments: acceptedChanges) func aCombinedImageMayFillItsNameAndResolveItsOwnIndexes(changes: [HIDPP.Profile.Change]) async throws {
        try await Conversation(with: bluetoothMouse, memory, profile(in: onboard(layout: "08"))).mouse { mouse in
            let slot = try await mouse.read(HIDPP.profile(at: 2), until: deadline)
            expectNoDifference(slot.fit(changes), [])
        }
    }

    @Test(arguments: refusedStores) func storageStartsOnlyOverTheImageItRead(index: UInt8, prior: [Exchange], live: [Exchange], error: DeviceError) async throws {
        try await Conversation(with: bluetoothMouse, memory, prior, live).mouse { mouse in
            let slot = try await mouse.read(HIDPP.profile(at: index), until: deadline)
            await #expect(throws: error) { try await mouse.write(HIDPP.profileImage, edits, expecting: slot, until: deadline) }
        }
    }

    @Test func anotherOpeningRefusesAnEqualUnitsEarlierProfile() async throws {
        let fixture = DeviceFixture()
        let earlier = try await Conversation(with: bluetoothMouse, memory, profile(), on: fixture).mouse { mouse in try await mouse.read(HIDPP.profile(at: 2), until: deadline) }
        try await Conversation(with: bluetoothMouse, directMouse, on: fixture).mouse { mouse in
            await #expect(throws: DeviceError.staleTarget) { try await mouse.write(HIDPP.profileImage, edits, expecting: earlier, until: deadline) }
        }
    }

    @Test func aStoredSectorStartsOnceFinishesOnceAndIsReadBackWhole() async throws {
        let store: [Exchange] = ["11 FF 12 6t 00 02 00 00 00 FF > 11 FF 12 6t"] + chunks(storedSector).map { chunk in "\(chunk) > 11 FF 12 7t" } + ["11 FF 12 8t > 11 FF 12 8t"]
        try await Conversation(with: bluetoothMouse, memory, profile(), profile(), store, profile(storedSector)).mouse { mouse in
            let edit = try await mouse.write(HIDPP.profileImage, edits, expecting: mouse.read(HIDPP.profile(at: 2), until: deadline), until: deadline)
            let attempt = try #require(edit.attempt)
            #expect(attempt.stopped == nil)
            #expect(attempt.writes.map(\.storage) == Array(repeating: .sector(2), count: store.count))
            #expect(attempt.writes.map(\.fields) as? [[HIDPP.Field]] == Array(repeating: [.profileData], count: store.count))
            expectNoDifference(attempt.prior.image, capturedSector)
            expectNoDifference(try attempt.readback.get().image, storedSector)
            #expect(edit.matchesRequestedImage == true)
        }
    }

    @Test func aRefusedChunkKeepsTheAcknowledgedPrefixWithoutFinishOrReplay() async throws {
        let sent = chunks(storedSector)
        let store: [Exchange] = ["11 FF 12 6t 00 02 00 00 00 FF > 11 FF 12 6t", "\(sent[0]) > 11 FF 12 7t", "\(sent[1]) > 11 FF 12 7t", "\(sent[2]) > 11 FF FF 12 7t 07"]
        let partial = Data(storedSector.prefix(32)) + capturedSector.dropFirst(32)
        try await Conversation(with: bluetoothMouse, memory, profile(), profile(), store, profile(partial)).mouse { mouse in
            let edit = try await mouse.write(HIDPP.profileImage, edits, expecting: mouse.read(HIDPP.profile(at: 2), until: deadline), until: deadline)
            let (attempt, refusal) = (try #require(edit.attempt), DeviceError.refused(report("11 FF FF 12 71 07 @20")))
            #expect(attempt.stopped == refusal)
            #expect(attempt.writes.compactMap(\.acknowledgment).map(\.failure) == [nil, nil, nil, refusal])
            #expect(attempt.readback.failure == .profile([.image(slot: 2)]))
            #expect(edit.matchesRequestedImage == nil)
        }
    }

    // --- [SELECTION]

    @Test func selectingAProfileNeedsAnEnabledEntryAndItsOwnReadback() async throws {
        let before = onboard(selected: "01")
        try await Conversation(with: bluetoothMouse, memory, before, before, ["11 FF 12 3t 00 02 00 > 11 FF 12 3t"], onboard()).mouse { mouse in
            let current = try await mouse.read(HIDPP.onboardProfiles, until: deadline)
            await #expect(throws: DeviceError.unsupportedReport) { try await mouse.write(HIDPP.onboardSelection, .profile(1), expecting: current, until: deadline) }
            let (prior, now) = try await mouse.write(HIDPP.onboardSelection, .profile(2), expecting: current, until: deadline).confirmed([HIDPP.Field.profile])
            #expect([prior.index, now.index] == [1, 2])
            #expect(try now.matches(.profile(2)))
            #expect(try !prior.matches(.profile(2)))
        }
    }

    @Test func aModeChangeExpiresAnEqualResolutionIndex() async throws {
        let host = onboard(mode: "02")
        try await Conversation(with: bluetoothMouse, memory, [dpiIndex("02")], host, host, ["11 FF 12 1t 01 > 11 FF 12 1t"], onboard(), [dpiIndex("02")]).mouse { mouse in
            let index = try await mouse.read(HIDPP.dpiIndex, until: deadline)
            let (prior, now) = try await mouse.write(HIDPP.onboardSelection, .mode(.onboard), expecting: mouse.read(HIDPP.onboardProfiles, until: deadline), until: deadline).confirmed([
                HIDPP.Field.mode
            ])
            #expect([prior.mode, now.mode] == [.host, .onboard])
            await #expect(throws: DeviceError.conflict) { try await mouse.write(HIDPP.dpiSelection, 4, expecting: index, until: deadline) }
        }
    }

    @Test func resolutionIndexesRunFromZeroThroughFour() async throws {
        try await Conversation(with: bluetoothMouse, memory, [dpiIndex("00"), dpiIndex("00"), "11 FF 12 Ct 04 > 11 FF 12 Ct", dpiIndex("04")]).mouse { mouse in
            let current = try await mouse.read(HIDPP.dpiIndex, until: deadline)
            await #expect(throws: DeviceError.unsupportedReport) { try await mouse.write(HIDPP.dpiSelection, 5, expecting: current, until: deadline) }
            let (prior, now) = try await mouse.write(HIDPP.dpiSelection, 4, expecting: current, until: deadline).confirmed([HIDPP.Field.dpiIndex])
            #expect([prior.index, now.index] == [0, 4])
        }
    }
}
