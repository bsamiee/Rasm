internal import CasePathsCore
internal import CustomDump
internal import Encoding
internal import Foundation
internal import Testing

@testable internal import HIDDevices

// --- [FIXTURES] ------------------------------------------------------------------------

private let haptics = directMouse + [feature("19 B0", at: "0A"), "11 FF 0A 0t > 11 FF 0A 0t 00 00 00 00 08 00 00 05"]
private func state(_ bytes: String) -> Exchange { "11 FF 0A 1t > 11 FF 0A 1t \(bytes)" }

private let forceTable = directMouse + [feature("19 C0", at: "0B"), "11 FF 0B 0t > 11 FF 0B 0t 01"]
private func button(_ bytes: String) -> Exchange { "11 FF 0B 1t 00 > 11 FF 0B 1t \(bytes)" }
private func threshold(_ bytes: String) -> Exchange { "11 FF 0B 2t 00 > 11 FF 0B 2t \(bytes)" }

private let malformedButtons: [(bytes: String, offset: Int)] = [("00 01 00 C8 00 C8 01 F4", 10), ("00 01 01 90 01 2C 00 64", 6)]

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.timeLimit(.minutes(1))) struct HapticTests {

    // --- [WAVEFORMS]

    @Test func aReadingNamesItsSwitchesLevelsAndWaveforms() async throws {
        let reading = try await Conversation(with: bluetoothMouse, haptics, [state("03 3C 25")]).mouse { mouse in try await mouse.read(HIDPP.haptics, until: deadline) }
        #expect(reading.isEnabled && reading.savesPower)
        expectNoDifference([reading.intensity, reading.levelStep, reading.levelCount], [60, 2, 5])
        expectNoDifference(reading.waveforms, [.known(.sharpStateChange), .known(.sharpCollision), .known(.whisperCollision)])
    }

    @Test func aBatchKeepsTheFailedCapabilityAndReadsTheNextFeature() async throws {
        let incomplete: [Exchange] = [feature("19 B0", at: "0A"), "11 FF 0A 0t > 10 FF 0A 0t 00 00 00", "11 FF 0A 3t > 11 FF 0A 3t 00"]
        let mouse = device(0x046D, 0xB034, usage: (0xFF43, 0x0202), input: [0x10: 7, 0x11: 20], output: [0x11: 20])
        try await Conversation(with: mouse, directMouse, incomplete).mouse { mouse in
            let (reading, status) = try await mouse.read(HIDPP.haptics, HIDPP.hapticStatus, timeout: .seconds(1))
            #expect(reading.failure?.stage == .malformed(wire("10 FF 0A 01 00 00 00"), offset: 7))
            #expect(try status.get().isReady)
        }
    }

    @Test func anEditTogglesOnlyItsOwnSwitch() async throws {
        let script = [state("02 28 25"), state("02 28 25"), "11 FF 0A 2t 03 4B > 11 FF 0A 2t 03 4B", state("03 4B 25")]
        try await Conversation(with: bluetoothMouse, haptics, script).mouse { mouse in
            let prior = try await mouse.read(HIDPP.haptics, until: deadline)
            await #expect(throws: DeviceError.unsupportedReport) { try await mouse.write(HIDPP.hapticSettings, .init(intensity: 101), expecting: prior, until: deadline) }
            let (_, now) = try await mouse.write(HIDPP.hapticSettings, .init(isEnabled: true, intensity: 75), expecting: prior, until: deadline).confirmed([HIDPP.Field.hapticEnabled, .hapticIntensity]
            )
            #expect(now.isEnabled && now.savesPower && now.intensity == 75)
        }
    }

    @Test func anIntensityPastTheScaleIsMalformed() async throws {
        try await Conversation(with: bluetoothMouse, haptics, [state("03 65 25")]).mouse { mouse in
            let error = await #expect(throws: DeviceError.self) { try await mouse.read(HIDPP.haptics, until: deadline) }
            #expect(error?.stage == .malformed(wire("11 FF 0A 11 03 65 25 @20"), offset: 5))
        }
    }

    @Test(arguments: [("00", DeviceError?.none), ("01", .refused(report("11 FF 0A 31 01 @20")))]) func aWaveformPlaysOnlyOnAReadyMotorThatHasIt(status: String, refusal: DeviceError?) async throws {
        let played: [Exchange] = refusal == nil ? ["11 FF 0A 4t 02 > 11 FF 0A 4t 02"] : []
        try await Conversation(with: bluetoothMouse, haptics, [state("03 3C 25"), "11 FF 0A 3t > 11 FF 0A 3t \(status)"], played).mouse { mouse in
            let reading = try await mouse.read(HIDPP.haptics, until: deadline)
            await #expect(throws: DeviceError.unsupportedReport) { try await mouse.play(.known(.dampCollision), using: reading, until: deadline) }
            let result = await Result { () async throws(DeviceError) in try await mouse.play(.known(.sharpCollision), using: reading, until: deadline).packet }.mapError(\.stage)
            #expect(result.failure == refusal)
            #expect(result.success == (refusal == nil ? wire("11 FF 0A 41 02 @20") : nil))
        }
    }

    // --- [FORCE_BUTTONS]

    @Test(arguments: malformedButtons) func aButtonOutsideItsOwnRangeIsMalformed(bytes: String, offset: Int) async throws {
        let rows = try await Conversation(with: bluetoothMouse, forceTable, [button(bytes)]).mouse { mouse in try await mouse.read(HIDPP.forceButtons, until: deadline) }
        expectNoDifference(rows.map { $0.failure?.stage }, [.malformed(wire("11 FF 0B 11 \(bytes) @20"), offset: offset)])
    }

    @Test(arguments: ["00 63", "01 2D"]) func aThresholdOutsideTheAdvertisedRangeFailsItsOwnRow(bytes: String) async throws {
        let script = [button("00 01 00 C8 01 2C 00 64"), threshold(bytes)]
        let rows = try await Conversation(with: bluetoothMouse, forceTable, script).mouse { mouse in try await mouse.read(HIDPP.forceButtons, until: deadline) }
        expectNoDifference(rows.map { $0.failure?.stage }, [.malformed(wire("11 FF 0B 21 \(bytes) @20"), offset: 4)])
    }

    @Test func aThresholdNeedsAChangeableButtonAndItsRange() async throws {
        let script = [button("00 01 00 C8 01 2C 00 64"), threshold("00 C8"), threshold("00 C8"), "11 FF 0B 3t 00 00 FA > 11 FF 0B 3t 00 00 FA", threshold("00 FA")]
        try await Conversation(with: bluetoothMouse, forceTable, script).mouse { mouse in
            let prior = try #require(try await mouse.read(HIDPP.forceButtons, until: deadline).first).get()
            expectNoDifference([prior.range.lowerBound, prior.range.upperBound, prior.defaultThreshold, prior.threshold], [100, 300, 200, 200])
            await #expect(throws: DeviceError.unsupportedReport) { try await mouse.write(HIDPP.forceThreshold, 350, expecting: prior, until: deadline) }
            let (_, now) = try await mouse.write(HIDPP.forceThreshold, 250, expecting: prior, until: deadline).confirmed([HIDPP.Field.forceThreshold(0)])
            #expect(now.threshold == 250)
        }
    }

    @Test func aFixedButtonRefusesEveryThreshold() async throws {
        try await Conversation(with: bluetoothMouse, forceTable, [button("00 00 00 C8 01 2C 00 64"), threshold("00 C8")]).mouse { mouse in
            let fixed = try #require(try await mouse.read(HIDPP.forceButtons, until: deadline).first).get()
            await #expect(throws: DeviceError.unsupportedReport) { try await mouse.write(HIDPP.forceThreshold, 250, expecting: fixed, until: deadline) }
        }
    }
}
