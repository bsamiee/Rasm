internal import AccessibilityControl
internal import AppKit
internal import ApplicationServices.HIServices
internal import CasePathsCore
internal import CoreGraphics
internal import CustomDump
internal import Encoding
internal import Foundation
internal import Testing

@testable internal import Automation

// --- [TESTS] ---------------------------------------------------------------------------

struct AttributeValueCodecTests {

    // --- [CODING]

    @Test func aMalformedRowKeepsTheNextRowsIndex() throws {
        let reply = ["rows": [1.5, Double.nan, 2.5]] as NSDictionary
        let value = try #require(AttributeValue.decode(reply))
        let native = value.record?["rows"]?.list
        expectNoDifference(native?.firstIndex(of: .real(value: 2.5)), 2)
        expectNoDifference(native?.firstIndex(of: .malformed), 1)
        let observation = InterfaceQuery.Results.Observation<AXElementHandle>.read(.value(value))
        let wire = try JSONValue(encoding: observation.resolving { _ -> ElementReference? in nil })
        let rows = try #require(wire["value"]?["fields"]?["rows"]?["values"]?.array)
        expectNoDifference(rows, [.object(["_tag": .string("real"), "value": .number(1.5)]), .object(["_tag": .string("malformed")]), .object(["_tag": .string("real"), "value": .number(2.5)])])
    }

    @Test(
        arguments: [
            (.bool(value: false), #"{"_tag":"bool","value":false}"#), (.range(location: 2, length: 5), #"{"_tag":"range","length":5,"location":2}"#),
            (.integer(value: Int.max), #"{"_tag":"integer","value":"\#(Int.max)"}"#), (.unsigned(value: .init(UInt.max)), #"{"_tag":"unsigned","value":"\#(UInt.max)"}"#),
            (.list(values: [.element(id: 9), .text(value: "Untitled")]), #"{"_tag":"list","values":[{"_tag":"element","id":9},{"_tag":"text","value":"Untitled"}]}"#),
            (.refused(error: .known(.cannotComplete)), #"{"_tag":"refused","error":-25204}"#),
            (.color(value: CGColor(srgbRed: 1, green: 0.5, blue: 0.25, alpha: 1)), #"{"_tag":"color","value":{"kCGColorComponents":[1,0.5,0.25,1],"kCGColorContentHeadroom":1,"kCGColorSpace":15}}"#)
        ] as [(AttributeValue<Int>, String)]) func encodesTaggedVariantsMatchingProtocolContract(value: AttributeValue<Int>, expected: String) throws
    { expectNoDifference(try JSONEncoder(outputFormatting: [.sortedKeys]).encode(value), Data(expected.utf8)) }

    @Test(
        arguments: [
            ("true", .bool(true)), ("1", .number(1)), ("1.5", .number(1.5)), (#""1.5""#, .text("1.5")), (#""2001-01-01T00:00:00Z""#, .text("2001-01-01T00:00:00Z")),
            (#"{"date":"2001-01-01T00:00:00Z"}"#, .date(Date(timeIntervalSinceReferenceDate: 0))), ("[[10,20],[300,200]]", .rect(CGRect(x: 10, y: 20, width: 300, height: 200)))
        ] as [(String, AttributeScalar)]) func aScalarKeepsTheKindItsJSONStates(raw: String, scalar: AttributeScalar) throws
    {
        let data = Data(raw.utf8)
        expectNoDifference(try JSONDecoder(dateDecodingStrategy: .iso8601).decode(AttributeScalar.self, from: data), scalar)
        expectNoDifference(try JSONEncoder(outputFormatting: [], dateEncodingStrategy: .iso8601).encode(scalar), data)
    }

    @Test func aReturnedElementCanBeQueriedPressedOrCaptured() throws {
        let slot = ElementReference.Slot(session: UUID(), slot: 3)
        let parent = ElementReference.bound(slot)
        let answer = InterfaceQuery.Results.Attribute(name: NSAccessibility.Attribute.parent.rawValue, observation: .read(.value(.element(id: parent))))
        let read = try JSONValue(encoding: answer)
        let reference = try #require(read["observation"]?["value"]?["id"])
        expectNoDifference(reference, .object(["session": .string(slot.session.uuidString), "slot": .integer(Int128(slot.slot))]))
        let target = JSONValue.object(["_tag": .string("element"), "ref": reference])
        let root = try target.decoded(as: InterfaceQuery.Root.self)
        #expect(diff(root, .element(ref: parent)) == nil)
        expectNoDifference(try JSONValue.object(["_tag": .string("press"), "at": reference]).decoded(as: ActionStep.self).target, parent)
        expectNoDifference(try target.decoded(), Capture.Source.element(ref: parent))
    }

    @Test(arguments: ["null", "[true]", #"{"value":true}"#]) func refusesInvalidScalarJSONPayloads(raw: String) {
        #expect(throws: DecodingError.self) { try JSONDecoder().decode(AttributeScalar.self, from: Data(raw.utf8)) }
    }

    // --- [READBACK]

    @Test(arguments: [("••••", false), ("•••", false), ("pass", true)]) func onlyTheAskedTextConfirmsAWrite(shown: String, holds: Bool) {
        #expect(AttributeScalar.text(shown).states(.text("pass")) == holds)
    }

    @Test(arguments: [(nil, false, false), (.text(""), false, true), (.text("\n"), true, true), (.text("\n"), false, false), (.text(" "), true, false)] as [(AttributeScalar?, Bool, Bool)])
    func aClearedFieldCanKeepALineBreak(shown: AttributeScalar?, keepsLineBreak: Bool, holds: Bool) { #expect(shown.states(.text(""), emptyAllowsNewline: keepsLineBreak) == holds) }

    @Test(arguments: [("example.org/a", true), ("example.org/b", false), ("de.example.org/a", false), ("example.org:8443/a", false), ("user@example.org/a", false)])
    func anAddressFieldMayLeaveOutTheScheme(shown: String, holds: Bool) { #expect(AttributeScalar.text(shown).states(.text("https://example.org/a")) == holds) }

    @Test(
        arguments: [
            (.number(10.2), .number(10), 0.5, true), (.number(10.5), .number(10), 0.5, false), (.number(10.2), .number(10), nil, false), (.number(Double(Float(0.1))), .number(0.1), nil, false),
            (.number(0.1), .number(0.1), nil, true), (.text("1.50"), .number(1.5), nil, true), (.number(1), .bool(true), nil, true), (.number(0), .bool(true), nil, false)
        ] as [(AttributeScalar, AttributeScalar, Double?, Bool)]) func numbersMustMatchExactlyWithoutAStep(shown: AttributeScalar, asked: AttributeScalar, step: Double?, holds: Bool)
    { #expect(shown.states(asked, within: step) == holds) }
}
