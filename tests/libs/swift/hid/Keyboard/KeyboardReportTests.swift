internal import CasePathsCore
internal import CoreGraphics
internal import CoreHID
internal import CustomDump
internal import Encoding
internal import Foundation
internal import IOKit.hid
internal import Tagged
internal import Testing

@testable internal import HIDDevices
@testable internal import Keyboard

// --- [OPERATIONS] ----------------------------------------------------------------------

extension KeyboardReport {
    fileprivate var edges: [(press: Press, change: Change)]? {
        samples.reduce([]) { edges, entry in
            switch (edges, entry.sample) {
            case (let edges?, .changes(let changes)): edges + changes
            case (nil, _), (_, .unknown): nil
            }
        }
    }
}

extension KeyboardReport.Decoder {
    fileprivate init(_ descriptor: String, replacing output: Set<HIDUsage>? = nil, swappingISO: Bool = false) throws(DeviceError) {
        try self.init(HIDConnection.Descriptor(bytes: bytes(descriptor)), elements: [], replacing: output, swappingISO: swappingISO)
    }
}

// --- [FIXTURES] ------------------------------------------------------------------------

let (keyA, keyB, acBack) = (HIDUsage.keyboardOrKeypad(.keyboardA), HIDUsage.keyboardOrKeypad(.keyboardB), HIDUsage.consumer(.acBack))

private let (leftControl, grave, section) = (key(0xE0), key(0x35), key(0x64))
private let everyKey = Set((Array(0x04...0x65) + Array(0xE0...0xE7)).map(key))

func bytes(_ text: String) -> Data { Data(text.split(separator: " ").compactMap { byte in UInt8(byte, radix: 16) }) }

private func key(_ usage: UInt16) -> HIDUsage { HIDUsage(page: HIDUsage.KeyboardOrKeypadUsage.page, usage: usage) }

// --- [DESCRIPTORS]

private let bootKeyboard = """
    05 01 09 06 A1 01 85 01 05 07 19 E0 29 E7 15 00 25 01 75 01 95 08 81 02 75 08 95 01 81 01 05 07 19 00 29 65 15 00 25 65 75 08 95 06 81 00 \
    05 08 19 01 29 05 15 00 25 01 75 01 95 05 91 02 75 03 95 01 91 01 C0
    """

private let consumerArray = "05 0C 09 01 A1 01 85 01 0A E9 00 0A 24 02 15 01 25 02 75 08 95 01 81 00 C0"
private let graveKey = "05 01 09 06 A1 01 85 01 05 07 09 35 15 00 25 01 75 01 95 01 81 02 75 07 95 01 81 01 C0"
private let pointerKeys = "05 01 09 02 A1 01 85 01 05 07 19 04 29 07 15 00 25 01 75 01 95 04 81 02 75 04 95 01 81 01 05 01 09 30 09 31 15 81 25 7F 75 08 95 02 81 06 C0"
private let repeatedKey = "05 01 09 06 A1 01 85 01 05 07 09 04 09 04 15 00 25 01 75 01 95 02 81 02 75 06 95 01 81 01 C0"
private let unnumberedKeys = "05 01 09 06 A1 01 05 07 19 04 29 05 15 00 25 01 75 01 95 02 81 02 75 06 95 01 81 01 C0"

// --- [PACKETS]

private struct Capture: Sendable {
    let descriptor: String
    let packets: [(payload: String, changes: [KeyboardReport.Change]?)]
}

private let captures = [
    Capture(
        descriptor: bootKeyboard,
        packets: [
            ("01 00 04 05 00 00 00 00", [.pressed(leftControl), .pressed(keyA), .pressed(keyB)]), ("01 00 05 04 04 00 00 00", []), ("01 00 05 04 00 00 00 00", []), ("01 00 01 01 01 01 01 01", nil),
            ("00 00 00 00 00 00 00 00", [.released(keyA), .released(keyB), .released(leftControl)])
        ]), Capture(descriptor: repeatedKey, packets: [("03", [.pressed(keyA), .pressed(keyA)]), ("02", [.released(keyA)]), ("00", [.released(keyA)])]),
    Capture(descriptor: consumerArray, packets: [("02", [.pressed(acBack)]), ("00", [.released(acBack)])])
]

private let connection = HIDConnection.ID(UUID())

private func event(_ input: HIDConnection.Event.Input, ordinal: UInt64 = 1, from id: HIDConnection.ID = connection) -> HIDConnection.Event {
    HIDConnection.Event(connectionID: id, ordinal: ordinal, receivedAt: ContinuousClock().systemEpoch, input: input)
}

private func packet(_ payload: String, from id: HIDConnection.ID = connection) -> HIDConnection.Event {
    event(.report(HIDReport(type: .input, id: HIDReportID(rawValue: 1), payload: bytes(payload)), timestamp: .ioKit(1), decoded: nil), from: id)
}

// --- [HARDWARE]

private let standards: [(standard: Int?, layout: Int?, type: KeyboardReport.StandardType?)] = [
    (Int(kIOHIDStandardTypeANSI), Int(kIOHIDKeyboardPhysicalLayoutType101), .ansi), (Int(kIOHIDStandardTypeISO), nil, .iso), (nil, Int(kIOHIDKeyboardPhysicalLayoutType106), .jis),
    (Int(kIOHIDStandardTypeISO), Int(kIOHIDKeyboardPhysicalLayoutType101), nil), (nil, nil, nil)
]

// --- [TESTS] ---------------------------------------------------------------------------

struct KeyboardReportTests {
    @Test func multilevelKeysRetainTheirFirstNonzeroValueUntilRelease() throws {
        var decoder = try KeyboardReport.Decoder("05 01 09 06 A1 01 85 01 05 07 09 04 15 00 25 03 75 02 95 01 81 02 75 06 95 01 81 01 C0")
        let values = try ["02", "03", "00"].map { payload in try decoder.receive(packet(payload)).flatMap { $0.edges ?? [] }.map(\.press.integerValue) }
        expectNoDifference(values, [[2], [], [2]])
    }

    @Test func aReleasedSideIsNeverResurrectedWhenTheMaskEnds() {
        var held = HeldKeys<Int>()
        let shift = HIDUsage.keyboardOrKeypad(.keyboardRightShift)
        _ = held.replace([shift], for: 1)
        let mask = Modifier.flags(for: shift) ?? []
        expectNoDifference(held.replace([keyA], for: 2, suppressing: mask), [.released(shift), .pressed(keyA)])
        expectNoDifference(held.release(1), [])
        expectNoDifference(held.release(2), [.released(keyA)])
    }

    // --- [PACKETS]

    @Test(arguments: captures) private func eachPacketReportsTheKeysItChanged(capture: Capture) throws {
        var decoder = try KeyboardReport.Decoder(capture.descriptor)
        let changes = try capture.packets.map { payload, _ -> [KeyboardReport.Change]? in
            let reports = try decoder.receive(packet(payload))
            return try #require(reports.first).edges?.map(\.change)
        }
        expectNoDifference(changes, capture.packets.map(\.changes))
    }

    @Test func groupedElementValuesKeepTheirOrderAndPressIdentity() throws {
        let descriptor = HIDConnection.Descriptor(bytes: bytes(unnumberedKeys))
        let keys = [keyA, keyB].enumerated().map { position, usage in HIDConnection.Element(type: .input, usage: usage, reportSize: 1, fieldIndex: 0, position: position) }
        var decoder = try KeyboardReport.Decoder(descriptor, elements: keys)
        let values = [(keys[0], UInt8(1), UInt64(1)), (keys[1], 1, 1), (keys[0], 0, 2), (keys[0], 1, 2)].map { key, value, tick in
            HIDConnection.Value(id: key.id, bytes: Data([value]), timestamp: .ioKit(tick))
        }
        let reports = try decoder.receive(event(.elements(values), ordinal: 9))
        expectNoDifference(reports.map(\.event.ordinal), [9, 9, 9])
        expectNoDifference(reports.map { report in report.edges?.map(\.change) }, [[.pressed(keyA), .pressed(keyB)], [.released(keyA)], [.pressed(keyA)]])
        let presses = reports.compactMap { report in report.edges?.first?.press }
        try #require(presses.count == 3)
        #expect(presses[0] == presses[1])
        #expect(presses[2] != presses[0])
    }

    // --- [REPLACEMENT]

    @Test(arguments: [(pointerKeys, everyKey), (bootKeyboard, [keyA])] as [(String, Set<HIDUsage>)]) func replacementNeedsEveryKeyOfAKeyboard(descriptor: String, output: Set<HIDUsage>) {
        #expect(throws: DeviceError.unsupportedReport) { try KeyboardReport.Decoder(descriptor, replacing: output) }
    }

    @Test func replacementStopsAtRolloverAndAtChangedAccess() throws {
        var decoder = try KeyboardReport.Decoder(bootKeyboard, replacing: everyKey)
        #expect(throws: DeviceError.inputLost) { try decoder.receive(packet("00 00 01 00 00 00 00 00")) }
        let error = #expect(throws: DeviceError.self) { try decoder.receive(event(.seized, ordinal: 7)) }
        #expect(error?[case: \.accessChanged]?.ordinal == 7)
    }

    @Test func aHeldKeyKeepsTheUsageItWasPressedAs() throws {
        var decoder = try KeyboardReport.Decoder(bootKeyboard, replacing: everyKey, swappingISO: true)
        let changes = { (payload: String) in try decoder.receive(packet(payload)).first?.edges?.map(\.change) }
        expectNoDifference(try changes("00 00 35 00 00 00 00 00"), [.pressed(section)])
        try decoder.setSwappingISO(false)
        expectNoDifference(try changes("00 00 00 00 00 00 00 00"), [.released(section)])
        expectNoDifference(try changes("00 00 35 00 00 00 00 00"), [.pressed(grave)])
    }

    @Test func aSwapNeedsBothItsKeysAndSparesAHeldOne() throws {
        var decoder = try KeyboardReport.Decoder(graveKey, replacing: [grave])
        _ = try decoder.receive(packet("01"))
        #expect(throws: DeviceError.unsupportedReport) { try decoder.setSwappingISO(true) }
        expectNoDifference(try decoder.receive(packet("00")).first?.edges?.map(\.change), [.released(grave)])
    }

    @Test func overlappingOwnersReleaseInReverseOnlyWhatNoOtherHolds() {
        let (command, option, shift) = (key(0xE3), key(0xE2), key(0xE1))
        var held = HeldKeys<String>()
        expectNoDifference(held.replace([leftControl, command, option], for: "right option"), [.pressed(leftControl), .pressed(command), .pressed(option)])
        expectNoDifference(held.replace([option, leftControl, shift], for: "right shift"), [.pressed(shift)])
        expectNoDifference(held.replace([("A", [keyA]), ("chord", [shift]), ("right shift", [option])]), [.pressed(keyA)])
        expectNoDifference(held.release("right option"), [.released(command), .released(leftControl)])
        expectNoDifference(held.release("absent"), [])
        expectNoDifference(held.releaseAll(), [.released(keyA), .released(shift), .released(option)])
        expectNoDifference(held.releaseAll(), [])
    }

    @Test func aStickyModifierStaysDownUntilTheNextKeyLifts() {
        let shift = key(0xE1)
        var held = HeldKeys<String>()
        expectNoDifference(held.latch([shift], .toggle) { _ in "sticky" }, [.pressed(shift)])
        #expect(held.flags.contains(.maskShift))
        expectNoDifference(held.replace([leftControl], for: "modifier"), [.pressed(leftControl)])
        expectNoDifference(held.replace([keyA], for: "letter"), [.pressed(keyA)])
        expectNoDifference(held.release("modifier"), [.released(leftControl)])
        expectNoDifference(held.release("letter"), [.released(keyA), .released(shift)])
        #expect(held.flags.isEmpty)
    }

    @Test func aStickyModifierToggledAgainLifts() {
        let shift = key(0xE1)
        var held = HeldKeys<String>()
        expectNoDifference(held.latch([shift], .toggle) { _ in "first" }, [.pressed(shift)])
        expectNoDifference(held.latch([shift], .toggle) { _ in "second" }, [.released(shift)])
        expectNoDifference(held.replace([keyA], for: "letter"), [.pressed(keyA)])
        expectNoDifference(held.release("letter"), [.released(keyA)])
    }

    @Test func stickyOnAndOffAreIndependentOfTheBindingThatSentThem() {
        let shift = key(0xE1)
        var held = HeldKeys<String>()
        expectNoDifference(held.latch([shift], .off) { _ in "a" }, [])
        expectNoDifference(held.latch([shift], .on) { _ in "a" }, [.pressed(shift)])
        expectNoDifference(held.latch([shift], .on) { _ in "b" }, [])
        expectNoDifference(held.latch([shift], .off) { _ in "c" }, [.released(shift)])
    }

    @Test func accompanyingModifiersLiftBeforeTheNextKeyAndTheirKeyStays() {
        let shift = key(0xE1)
        var held = HeldKeys<String>()
        expectNoDifference(held.replace([keyA], for: "remapped", accompaniedBy: [shift]), [.pressed(shift), .pressed(keyA)])
        expectNoDifference(held.replace([leftControl], for: "modifier"), [.pressed(leftControl)])
        expectNoDifference(held.replace([keyB], for: "other"), [.released(shift), .pressed(keyB)])
        expectNoDifference(held.release("remapped"), [.released(keyA)])
    }

    @Test func theKeyWithNoEventReleasesNothingAndPressesNothing() {
        var held = HeldKeys<String>()
        _ = held.replace([keyA], for: "held")
        expectNoDifference(held.replace([key(0)], for: "none"), [])
        expectNoDifference(held.release("held"), [.released(keyA)])
    }

    @Test func aTimedHoldLiftsAtItsExpiryAndNoSooner() {
        var held = HeldKeys<String>()
        expectNoDifference(held.replace([keyA], for: "timed", until: .milliseconds(80)), [.pressed(keyA)])
        expectNoDifference(held.replace([leftControl], for: "plain"), [.pressed(leftControl)])
        #expect(held.expires("timed"))
        #expect(!held.expires("plain"))
        expectNoDifference(held.deadline, .milliseconds(80))
        expectNoDifference(held.expire(at: .milliseconds(79)), [])
        expectNoDifference(held.expire(at: .milliseconds(80)), [.released(keyA)])
        expectNoDifference(held.deadline, nil)
        expectNoDifference(held.releaseAll(), [.released(leftControl)])
    }

    @Test func releasingAnOwnerAlsoLiftsWhatItLatched() {
        let shift = key(0xE1)
        var held = HeldKeys<String>()
        expectNoDifference(held.latch([shift], .toggle) { _ in "sticky" }, [.pressed(shift)])
        expectNoDifference(held.replace([keyA], for: "keyboard one"), [.pressed(keyA)])
        expectNoDifference(held.replace([leftControl], for: "keyboard two", until: .seconds(1)), [.pressed(leftControl)])
        expectNoDifference(held.release { $0 == "keyboard one" }, [.released(keyA), .released(shift)])
        expectNoDifference(held.deadline, .seconds(1))
        expectNoDifference(held.release { $0 == "keyboard two" }, [.released(leftControl)])
        expectNoDifference(held.deadline, nil)
    }

    @Test func aKeyHeldOnTwoKeyboardsLiftsWithTheLast() throws {
        let (keyboards, down, up) = ([connection, HIDConnection.ID(UUID())], "00 00 04 00 00 00 00 00", "00 00 00 00 00 00 00 00")
        var (decoders, held) = (try keyboards.map { _ in try KeyboardReport.Decoder(bootKeyboard) }, HeldKeys<KeyboardReport.Press>())
        let changes = try [(0, down), (1, down), (0, up), (1, up)].map { keyboard, payload -> [KeyboardReport.Change] in
            let report = try #require(try decoders[keyboard].receive(packet(payload, from: keyboards[keyboard])).first)
            return try #require(report.edges).flatMap { press, change in held.replace(change == .pressed(keyA) ? [keyA] : [], for: press) }
        }
        expectNoDifference(changes, [[.pressed(keyA)], [], [], [.released(keyA)]])
    }

    // --- [HARDWARE]

    @Test(arguments: standards) func aStandardTypeNeedsItsEvidenceToAgree(standard: Int?, layout: Int?, type: KeyboardReport.StandardType?) throws {
        let descriptor = HIDConnection.Descriptor(bytes: bytes(bootKeyboard), .init(standardType: standard, keyboardLayoutValue: layout))
        expectNoDifference(try KeyboardReport.Decoder(descriptor, elements: []).standardType, type)
    }

    @Test func aCapsLockWriteNamesOneOfEquallyLabeledLEDs() throws {
        let root = HIDConnection.Descriptor.Collection(id: 0, parent: nil, usage: .genericDesktop(.keyboard), type: .known(.application))
        let leds = (0..<2).map { _ in
            HIDConnection.Element(type: .output, usage: .led(.capsLock), reportID: HIDReportID(rawValue: 1), reportSize: 1, logicalMinimum: 0, logicalMaximum: 1, ancestry: [root])
        }
        let decoder = try KeyboardReport.Decoder(HIDConnection.Descriptor(bytes: bytes(bootKeyboard)), elements: leds)
        expectNoDifference(decoder.capsLockLEDs.map(\.id), leds.map(\.id))
        let writes = try [true, false].map { isOn in if case .write(let bytes) = try decoder.capsLock(isOn, on: leds[1].id) { bytes } else { [HIDConnection.Element.ID: Data]() } }
        expectNoDifference(writes, [[leds[1].id: Data([1])], [leds[1].id: Data([0])]])
        #expect(throws: DeviceError.unsupportedReport) { try decoder.capsLock(true, on: .init(UUID())) }
    }
}
