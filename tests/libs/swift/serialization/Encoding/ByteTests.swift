internal import CustomDump
internal import Encoding
internal import Foundation
internal import PropertyBased
internal import Testing

// --- [TESTS] ---------------------------------------------------------------------------

struct HexTests {
    @Test(arguments: [("", ""), ("f", "66"), ("fo", "666F"), ("foo", "666F6F"), ("foob", "666F6F62"), ("fooba", "666F6F6261"), ("foobar", "666F6F626172")]) func matchesTheBase16Vectors(
        text: String, hex: String
    ) throws {
        expectNoDifference(text.utf8.hexEncodedString(uppercase: true), hex)
        expectNoDifference(text.utf8.hexEncodedString(), hex.lowercased())
        expectNoDifference(try Data(hexEncoded: hex), Data(text.utf8))
    }

    @Test func preservesLeadingZerosInSinglePassHexEncoding() { expectNoDifference(AnySequence([UInt8(0), 15, 255]).hexEncodedString(), "000fff") }

    @Test func readsBackEveryByteInEitherCase() async {
        await propertyCheck(
            input: Gen<UInt8>.value().array(of: 0...64), Gen.bool, perform: { bytes, uppercase in expectNoDifference(try [UInt8](hexEncoded: bytes.hexEncodedString(uppercase: uppercase)), bytes) },
            sourceLocation: #Testing::sourceLocation)
    }

    @Test(
        arguments: [("0", .oddLength(1)), ("g00", .oddLength(3)), ("0g", .unexpectedByte(UInt8(ascii: "g"), offset: 1)), ("\u{FF21}\u{FF22}", .unexpectedByte(0xEF, offset: 0))]
            as [(String, CodingError)]) func refusesTextThatIsNotHex(text: String, expected: CodingError)
    {
        let failure = #expect(throws: CodingError.self) { try [UInt8](hexEncoded: text) }
        expectNoDifference(failure?.reason, expected.reason)
    }

    @Test func reportsSliceRelativeByteOffsetOnInvalidHex() {
        let slice = "xx00é".dropFirst(2)
        let failure = #expect(throws: CodingError.self) { try [UInt8](hexEncoded: slice) }
        expectNoDifference(failure?.reason, CodingError.unexpectedByte(0xC3, offset: 2).reason)
    }
}

struct RawSpanTests {
    @Test func wordsAndIdentifiersKeepTheirWireByteOrder() {
        let expected = UUID(uuidString: "00010203-0405-0607-0809-0A0B0C0D0E0F")
        expectNoDifference(UUID(high: 0x0001_0203_0405_0607, low: 0x0809_0A0B_0C0D_0E0F), expected)
        expectNoDifference(UInt16(0x0123).bytes(.bigEndian), [1, 35])
        expectNoDifference(UInt32(0x0123_4567).bytes(.littleEndian), [103, 69, 35, 1])
    }

    @Test(arguments: [(0, 0x0000_0201), (1, 0x0000_0002), (2, nil), (-1, nil), (Int.min, nil), (Int.max, nil), (nil, nil)] as [(Int?, UInt32?)]) func loadsAValueInsideItsBytes(
        offset: Int?, expected: UInt32?
    ) {
        let bytes: [UInt8] = [0x01, 0x02, 0x00, 0x00, 0x00]
        expectNoDifference(bytes.span.bytes.loadUnaligned(fromByteOffset: offset, as: UInt32.self).map(UInt32.init(littleEndian:)), expected)
    }
}

struct UTF8KeyTests {
    @Test func distinguishesCanonicalEquivalentsByExactUTF8Bytes() {
        let table: [UTF8Key: Int] = [UTF8Key("é"): 1, UTF8Key("e\u{301}"): 2]
        #expect(table.count == 2)
        let precomposed = String(decoding: [0xC3, 0xA9], as: UTF8.self)
        let decomposed = String(decoding: [0x65, 0xCC, 0x81], as: UTF8.self)
        #expect(table[UTF8Key(precomposed)] == 1)
        #expect(table[UTF8Key(decomposed)] == 2)
    }
}
