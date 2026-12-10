import CoreGraphics
import CustomDump
import Foundation
import KeyLayout
import TestSupport
import Testing

// --- [OPERATIONS] ----------------------------------------------------------------------

@Suite
struct KeyboardLayoutTests {
    private static func overwrite(_ value: UInt32, at offset: Int, in data: Data) -> Data {
        var bytes = [UInt8](data)
        bytes[offset] = UInt8(truncatingIfNeeded: value)
        bytes[offset + 1] = UInt8(truncatingIfNeeded: value >> 8)
        bytes[offset + 2] = UInt8(truncatingIfNeeded: value >> 16)
        bytes[offset + 3] = UInt8(truncatingIfNeeded: value >> 24)
        return Data(bytes)
    }

    private static func overwrite(_ value: UInt16, at offset: Int, in data: Data) -> Data {
        var bytes = [UInt8](data)
        bytes[offset] = UInt8(truncatingIfNeeded: value)
        bytes[offset + 1] = UInt8(truncatingIfNeeded: value >> 8)
        return Data(bytes)
    }

    private static func readUInt32(at offset: Int, in data: Data) -> UInt32 {
        UInt32(data[offset])
            | (UInt32(data[offset + 1]) << 8)
            | (UInt32(data[offset + 2]) << 16)
            | (UInt32(data[offset + 3]) << 24)
    }

    @Test
    func rejectsTruncatedOrEmptyLayoutData() {
        let emptyRejected = KeyboardLayout(data: Data(), keyboardType: KeyboardLayoutFixture.ansiKeyboardType) == nil
        let truncatedRejected = KeyboardLayout(data: Data([0x01, 0x02, 0x03]), keyboardType: KeyboardLayoutFixture.ansiKeyboardType) == nil
        #expect(emptyRejected)
        #expect(truncatedRejected)
    }

    @Test
    func rejectsEveryTruncatedPrefixAndCorruptedSubtableInUCKeyboardLayout() {
        let valid = KeyboardLayoutFixture.usANSI()
        let keyboardType = KeyboardLayoutFixture.ansiKeyboardType

        for prefixLength in stride(from: 0, to: valid.count, by: 7) {
            let truncated = valid.prefix(prefixLength)
            let rejected = KeyboardLayout(data: truncated, keyboardType: keyboardType) == nil
            #expect(rejected, "Expected truncated uchr of length \(prefixLength) to be rejected")
        }

        let modOffset = Int(Self.readUInt32(at: 12 + 28 + 8, in: valid))
        let charIndexOffset = Int(Self.readUInt32(at: 12 + 28 + 12, in: valid))
        let firstCharTableOffset = Int(Self.readUInt32(at: charIndexOffset + 8, in: valid))
        let stateIndexOffset = Int(Self.readUInt32(at: 12 + 28 + 16, in: valid))
        let firstRecordOffset = Int(Self.readUInt32(at: stateIndexOffset + 4, in: valid))
        let secondHeaderBase = 12 + 28

        let malformedCases: [(name: String, data: Data)] = [
            ("headerFormat", Self.overwrite(UInt16(0x9999), at: 0, in: valid)),
            ("zeroHeaderCount", Self.overwrite(UInt32(0), at: 8, in: valid)),
            ("overflowHeaderCount", Self.overwrite(UInt32.max, at: 8, in: valid)),
            ("badFeatureInfoOffset", Self.overwrite(UInt32(valid.count), at: 4, in: valid)),
            ("badModOffset", Self.overwrite(UInt32(valid.count), at: secondHeaderBase + 8, in: valid)),
            ("outOfRangeDefaultTable", Self.overwrite(UInt16(99), at: modOffset + 2, in: valid)),
            ("zeroKeyCount", Self.overwrite(UInt16(0), at: charIndexOffset + 2, in: valid)),
            ("invalidDeadStateRef", Self.overwrite(UInt16(0x4FFF), at: firstCharTableOffset, in: valid)),
            ("badStateIndexOffset", Self.overwrite(UInt32(valid.count), at: secondHeaderBase + 16, in: valid)),
            ("invalidEntryCount", Self.overwrite(UInt16(5000), at: firstRecordOffset + 4, in: valid)),
            ("badTerminatorsOffset", Self.overwrite(UInt32(valid.count), at: secondHeaderBase + 20, in: valid)),
            ("badSequenceOffset", Self.overwrite(UInt32(valid.count), at: secondHeaderBase + 24, in: valid)),
        ]
        for entry in malformedCases {
            let rejected = KeyboardLayout(data: entry.data, keyboardType: keyboardType) == nil
            #expect(rejected, "Expected malformed uchr (\(entry.name)) to be rejected")
        }
    }

    @Test
    func resolvesDirectShiftedAndDeadKeyStrokesFromUSANSIFixture() throws {
        let layout = try #require(
            KeyboardLayout(
                data: KeyboardLayoutFixture.usANSI(),
                keyboardType: KeyboardLayoutFixture.ansiKeyboardType,
            )
        )

        let lowerA = try #require(layout.strokes(typing: "a", holding: []))
        expectNoDifference(lowerA, [Stroke(code: 0, flags: [], text: .unicode("a"))])

        let upperA = try #require(layout.strokes(typing: "A", holding: []))
        expectNoDifference(upperA, [Stroke(code: 0, flags: Modifier.shift.key.flag, text: .unicode("A"))])

        let commandUpperA = try #require(layout.strokes(typing: "A", holding: [.command]))
        expectNoDifference(commandUpperA, [Stroke(code: 0, flags: [], text: .unicode("a"))])

        let acuteE = try #require(layout.strokes(typing: "é", holding: []))
        expectNoDifference(
            acuteE,
            [
                Stroke(code: 14, flags: Modifier.option.key.flag, text: .deadKey),
                Stroke(code: 14, flags: [], text: .unicode("é")),
            ],
        )

        let graveA = try #require(layout.strokes(typing: "à", holding: []))
        expectNoDifference(
            graveA,
            [
                Stroke(code: 50, flags: Modifier.option.key.flag, text: .deadKey),
                Stroke(code: 0, flags: [], text: .unicode("à")),
            ],
        )

        expectNoDifference(layout.strokes(typing: "é", holding: []), acuteE)
        expectNoDifference(layout.strokes(typing: "€", holding: []), nil)
    }
}
