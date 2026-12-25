internal import CoreGraphics
internal import CustomDump
internal import Encoding
internal import Foundation
internal import Tagged
internal import Testing
internal import WindowServer

@testable internal import Automation

// --- [TESTS] ---------------------------------------------------------------------------

struct AttributeValueCodecTests {
    @Test func encodesTaggedVariantsMatchingProtocolContract() throws {
        let encoder = JSONEncoder(outputFormatting: [.sortedKeys, .withoutEscapingSlashes])
        let values: [AttributeValue] = [.bool(value: false), .range(location: 2, length: 5), .list(values: [.element(id: 9), .text(value: "Untitled")]), .refused(error: OpenEnum(rawValue: -25_204))]
        expectNoDifference(
            String(decoding: try encoder.encode(values), as: UTF8.self),
            #"[{"_tag":"bool","value":false},{"_tag":"range","length":5,"location":2},{"_tag":"list","values":[{"_tag":"element","id":9},{"_tag":"text","value":"Untitled"}]},{"_tag":"refused","error":-25204}]"#
        )
    }

    @Test(
        arguments: [
            ("true", .bool(true)), ("1", .number(1)), ("1.5", .number(1.5)), (#""1.5""#, .text("1.5")), (#""2026-12-25T00:00:00Z""#, .text("2026-12-25T00:00:00Z")),
            ("[[10,20],[300,200]]", .rect(CGRect(x: 10, y: 20, width: 300, height: 200)))
        ] as [(String, AttributeValue.Scalar)]) func aScalarKeepsTheKindItsJSONStates(raw: String, scalar: AttributeValue.Scalar) throws
    { expectNoDifference(try JSONDecoder(dateDecodingStrategy: .iso8601).decode(AttributeValue.Scalar.self, from: Data(raw.utf8)), scalar) }

    @Test(arguments: ["null", "[true]", #"{"value":true}"#]) func refusesInvalidScalarJSONPayloads(raw: String) {
        #expect(throws: DecodingError.self) { try JSONDecoder().decode(AttributeValue.Scalar.self, from: Data(raw.utf8)) }
    }

    // --- [READ_BACK]

    @Test(arguments: [("••••", true), ("•••", false)]) func aSecureFieldHoldsTheTextAsManyBulletsLong(shown: String, holds: Bool) {
        expectNoDifference(AttributeValue.Scalar.text(shown).states(.text("pass"), masked: true), holds)
    }

    @Test(arguments: [(nil, false, true), (.text("\n"), true, true), (.text("\n"), false, false), (.text(" "), true, false)] as [(AttributeValue.Scalar?, Bool, Bool)])
    func aClearedFieldShowsNothingOrTheLineBreakItsKindKeeps(shown: AttributeValue.Scalar?, keepsLineBreak: Bool, holds: Bool) {
        expectNoDifference(shown.states(.text(""), emptyAllowsNewline: keepsLineBreak), holds)
    }

    @Test(arguments: [("en.wikipedia.org/wiki/Special:Search", true), ("en.wikipedia.org/wiki/Main_Page", false), ("de.wikipedia.org/wiki/Special:Search", false)])
    func anAddressFieldMayLeaveOutTheScheme(shown: String, holds: Bool) { expectNoDifference(AttributeValue.Scalar.text(shown).states(.text("https://en.wikipedia.org/wiki/Special:Search")), holds) }

    @Test(
        arguments: [
            (.number(10.2), .number(10), 0.5, true), (.number(10.5), .number(10), 0.5, false), (.number(10.2), .number(10), nil, false), (.number(Double(Float(0.1))), .number(0.1), nil, true),
            (.text("1.50"), .number(1.5), nil, true), (.number(1), .bool(true), nil, true), (.number(0), .bool(true), nil, false)
        ] as [(AttributeValue.Scalar, AttributeValue.Scalar, Double?, Bool)]) func aNumberHoldsLessThanAStepAwayOrToTheDigitsOfAFloat(
            shown: AttributeValue.Scalar, asked: AttributeValue.Scalar, step: Double?, holds: Bool
        )
    { expectNoDifference(shown.states(asked, within: step), holds) }
}
