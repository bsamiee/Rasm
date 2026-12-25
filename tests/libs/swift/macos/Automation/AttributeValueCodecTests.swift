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

    @Test func decodesScalarsAndEvaluatesMaskedAndToleranceMatches() throws {
        let scalars = try JSONDecoder(dateDecodingStrategy: .iso8601).decode([AttributeValue.Scalar].self, from: Data(#"[true,1,1.5,"1.5","hello","2026-12-25T00:00:00Z"]"#.utf8))
        expectNoDifference(scalars, [.bool(true), .number(1), .number(1.5), .text("1.5"), .text("hello"), .text("2026-12-25T00:00:00Z")])
        expectNoDifference(AttributeValue.Scalar.text("••••").states(.text("pass"), masked: true), true)
        expectNoDifference(AttributeValue.Scalar.text("••").states(.text("pass"), masked: true), false)
        expectNoDifference(AttributeValue.Scalar.number(1.0).states(.bool(true)), true)
        expectNoDifference(AttributeValue.Scalar.number(10.2).states(.number(10.0), within: 0.5), true)
    }

    @Test(arguments: ["null", "[true]", #"{"value":true}"#]) func refusesInvalidScalarJSONPayloads(raw: String) {
        #expect(throws: DecodingError.self) { try JSONDecoder().decode(AttributeValue.Scalar.self, from: Data(raw.utf8)) }
    }
}
