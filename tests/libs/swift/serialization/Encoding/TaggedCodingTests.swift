internal import CustomDump
internal import Encoding
internal import Foundation
internal import TestSupport
internal import Testing

// --- [FIXTURES] ------------------------------------------------------------------------

// --- [PAYLOADS]

private struct Numbered: Codable, Equatable { let number: Int }
private struct ReadOnlyValue: Decodable, Equatable { let value: Int }
private struct WriteOnlyValue: Encodable, Equatable { let value: Int }

private struct EmptyReservedThenThrow: Encodable {
    func encode(to encoder: any Encoder) throws {
        var fields = encoder.container(keyedBy: StringCodingKey.self)
        _ = fields.nestedContainer(keyedBy: StringCodingKey.self, forKey: "_tag")
        throw Refusal()
    }
}

private struct Nested: Encodable {
    let list: StringCodingKey
    let object: StringCodingKey

    func encode(to encoder: any Encoder) throws {
        var fields = encoder.container(keyedBy: StringCodingKey.self)
        var leaves = fields.nestedUnkeyedContainer(forKey: list)
        try leaves.encode(7)
        var parts = fields.nestedContainer(keyedBy: StringCodingKey.self, forKey: object)
        try parts.encode(8, forKey: "size")
    }
}

private struct RequiredTag: Decodable {
    enum CodingKeys: String, CodingKey { case tag = "_tag" }

    let tag: String
}

private struct WideOptional: Codable, Equatable {
    let signed: Int128?
    let unsigned: UInt128?
}

private class Plant: Encodable {}

private final class Tree: Plant {
    override func encode(to encoder: any Encoder) throws {
        var fields = encoder.container(keyedBy: StringCodingKey.self)
        try super.encode(to: fields.superEncoder())
    }
}

private enum Direction: String, Codable { case left }
private enum NotCodable {}

// --- [TAGGED_ENUMS]

@TaggedEncodable private enum AnonymousDefaultWritten { case retry(Int = 3) }
@TaggedEncodable private enum Branch { case grown(Nested, number: Int) }
@TaggedCodable private enum ClearingDefault: Equatable { case cleared(note: String? = .none) }
@TaggedCodable private enum Entry<Value: Equatable, Phantom>: Equatable { case entry(value: Value) }
@available(macOS 99, *) @TaggedCodable private enum Later { case open(Numbered) }
@TaggedEncodable private enum Nothing {}
@TaggedCodable private enum OptionalDatePayload: Equatable { case maybeAt(Date?) }
@TaggedCodable private enum Packet<T: Encodable>: Encodable, Equatable where T: Equatable { case value(T) }
@TaggedDecodable private enum Read: Equatable { case value(id: Int) }
@TaggedCodable private enum Sizing: Equatable { case sized(ratio: Double = 0.5, note: String? = "a") }
@TaggedDecodable private enum Tagless { case held(RequiredTag) }
@TaggedEncodable private enum Wood { case grown(Tree, super: Int) }
@TaggedEncodable private enum Written { case value(id: Int) }

@TaggedCodable private enum Dated: Equatable {
    case at(Date)
    case blob(Data)
    case link(URL)
    case paid(Decimal)
}

@TaggedCodable private enum Event: Equatable {
    case opened(Numbered)
    case moved(window: Int, title: String?, extra: Int?)
    case colliding(encoder: String, fields: [Int], tag: Bool)
    case prompting(default: Int?, `switch`: Bool)
    case measured(WideOptional)
    case turned(Direction)
    case listed([Int])
    case labeled(Numbered, note: String)
    case mapped([String: String])
    case paired(Int, Int)
    case both(Numbered, Numbered)
    case uniform(_ within: Double)
    case sample(Int, _ unit: String, Int)
    case retry(_ count: Int = 3)
    case closed
    case `default`
    #if os(macOS)
        case platform(id: Int)
    #else
        case platform(name: String)
    #endif
}

@TaggedEncodable private enum ReservedNestedFailure {
    case ok
    case broken(EmptyReservedThenThrow)
}

@TaggedCodable private enum ReservedPosition {
    case scalar(Int, _0: Int)
    case list([Int], _0: [Int])
    case date(Date, _0: Date)
}

@TaggedCodable(tag: "type", cases: .capitalized) private enum Shape: Equatable {
    case circle(radius: Double)
    case empty
}

private let events: [(Event, String)] = [
    (.opened(Numbered(number: 3)), #"{"_tag":"opened","number":3}"#), (.moved(window: 7, title: "Untitled", extra: 9), #"{"_tag":"moved","extra":9,"title":"Untitled","window":7}"#),
    (.moved(window: 7, title: nil, extra: nil), #"{"_tag":"moved","window":7}"#), (.colliding(encoder: "a", fields: [1], tag: true), #"{"_tag":"colliding","encoder":"a","fields":[1],"tag":true}"#),
    (.prompting(default: nil, switch: true), #"{"_tag":"prompting","switch":true}"#),
    (.measured(WideOptional(signed: .min, unsigned: .max)), #"{"_tag":"measured","signed":-170141183460469231731687303715884105728,"unsigned":340282366920938463463374607431768211455}"#),
    (.turned(.left), #"{"_0":"left","_tag":"turned"}"#), (.listed([1, 2]), #"{"_0":[1,2],"_tag":"listed"}"#), (.labeled(Numbered(number: 3), note: "a"), #"{"_tag":"labeled","note":"a","number":3}"#),
    (.mapped(["a": "b"]), #"{"_tag":"mapped","a":"b"}"#), (.paired(1, 2), #"{"_0":1,"_1":2,"_tag":"paired"}"#),
    (.both(Numbered(number: 1), Numbered(number: 2)), #"{"_0":{"number":1},"_1":{"number":2},"_tag":"both"}"#), (.uniform(0.5), #"{"_tag":"uniform","within":0.5}"#),
    (.sample(3, "px", 4), #"{"_0":3,"_2":4,"_tag":"sample","unit":"px"}"#), (.retry(3), #"{"_tag":"retry","count":3}"#), (.closed, #"{"_tag":"closed"}"#), (.default, #"{"_tag":"default"}"#)
]

// --- [TESTS] ---------------------------------------------------------------------------

struct TaggedCodingTests {

    // --- [CODING]

    @Test(arguments: events) private func writesACaseBesideItsFieldsAndReadsItBack(event: Event, text: String) throws {
        expectNoDifference(try json(event), text)
        expectNoDifference(try decoded(Event.self, text), event)
    }

    @Test(
        arguments: [
            (.at(Date(timeIntervalSince1970: 0)), #"{"_0":"1970-01-01T00:00:00Z","_tag":"at"}"#), (.blob(Data([1, 2, 3])), #"{"_0":"AQID","_tag":"blob"}"#),
            (.link(URL(filePath: "/a")), #"{"_0":"file:///a","_tag":"link"}"#), (.paid(12.5), #"{"_0":12.5,"_tag":"paid"}"#)
        ] as [(Dated, String)]) private func codesAPayloadByTheStrategiesOfItsCoder(value: Dated, text: String) throws
    {
        let (encoder, decoder) = (JSONEncoder(outputFormatting: [.sortedKeys, .withoutEscapingSlashes], dateEncodingStrategy: .iso8601), JSONDecoder(dateDecodingStrategy: .iso8601))
        expectNoDifference(try json(value, using: encoder), text)
        expectNoDifference(try decoded(Dated.self, text, using: decoder), value)
    }

    @Test func aFieldTheTextLeavesOutTakesTheDefaultOfItsCase() throws {
        let sizes = try decoded([Sizing].self, #"[{"_tag":"sized"},{"_tag":"sized","ratio":2,"note":null}]"#)
        expectNoDifference(sizes, [.sized(), .sized(ratio: 2, note: nil)])
        let encoded = try json(sizes)
        expectNoDifference(encoded, #"[{"_tag":"sized","note":"a","ratio":0.5},{"_tag":"sized","note":null,"ratio":2}]"#)
        expectNoDifference(try decoded([Sizing].self, encoded), sizes)
        expectNoDifference(try decoded(Event.self, #"{"_tag":"retry"}"#), .retry())
        expectNoDifference(try json(Event.retry()), #"{"_tag":"retry","count":3}"#)
        expectNoDifference(try json(AnonymousDefaultWritten.retry()), #"{"_0":3,"_tag":"retry"}"#)
        expectNoDifference(try json(ClearingDefault.cleared(note: nil)), #"{"_tag":"cleared","note":null}"#)
    }

    @Test func codesOptionalFoundationScalarsAtPositionZeroAndPreservesFirstReservedCollision() throws {
        let epoch = Date(timeIntervalSince1970: 0)
        let secondsEncoder = JSONEncoder(outputFormatting: .sortedKeys, dateEncodingStrategy: .secondsSince1970)
        let isoEncoder = JSONEncoder(outputFormatting: [.sortedKeys, .withoutEscapingSlashes], dateEncodingStrategy: .iso8601)
        expectNoDifference(try json(OptionalDatePayload.maybeAt(epoch), using: secondsEncoder), #"{"_0":0,"_tag":"maybeAt"}"#)
        expectNoDifference(try json(OptionalDatePayload.maybeAt(epoch), using: isoEncoder), #"{"_0":"1970-01-01T00:00:00Z","_tag":"maybeAt"}"#)
        expectNoDifference(try json(OptionalDatePayload.maybeAt(nil), using: isoEncoder), #"{"_0":null,"_tag":"maybeAt"}"#)

        let failure = #expect(throws: EncodingError.self) { try json([ReservedNestedFailure.ok, .broken(EmptyReservedThenThrow())]) }
        switch failure {
        case .invalidValue(_, let context):
            expectNoDifference(context.codingPath.map(\.intValue), [1, nil])
            expectNoDifference(context.codingPath.map(\.stringValue), ["Index 1", "_tag"])
        default: Issue.record("Expected reserved container collision, found \(String(describing: failure))")
        }
    }

    @Test func takesTheKeyAndCasingOfTheTagFromItsArguments() throws {
        expectNoDifference(try json([Shape.circle(radius: 2), .empty]), #"[{"radius":2,"type":"Circle"},{"type":"Empty"}]"#)
        expectNoDifference(try decoded([Shape].self, #"[{"radius":2,"type":"Circle"},{"type":"Empty"}]"#), [.circle(radius: 2), .empty])
    }

    @Test func boundsOnlyTheParametersAPayloadHolds() throws {
        expectNoDifference(try json(Entry<String, NotCodable>.entry(value: "a")), #"{"_tag":"entry","value":"a"}"#)
        expectNoDifference(try decoded(Entry<String, NotCodable>.self, #"{"_tag":"entry","value":"a"}"#), .entry(value: "a"))
        expectNoDifference(try json(Entry<WriteOnlyValue, NotCodable>.entry(value: WriteOnlyValue(value: 4))), #"{"_tag":"entry","value":{"value":4}}"#)
        expectNoDifference(try decoded(Entry<ReadOnlyValue, NotCodable>.self, #"{"_tag":"entry","value":{"value":4}}"#), .entry(value: ReadOnlyValue(value: 4)))
        expectNoDifference(try json(Packet<Int>.value(3)), #"{"_0":3,"_tag":"value"}"#)
        expectNoDifference(try json(Packet<WriteOnlyValue>.value(WriteOnlyValue(value: 3))), #"{"_tag":"value","value":3}"#)
        expectNoDifference(try json(Written.value(id: 1)), #"{"_tag":"value","id":1}"#)
        expectNoDifference(try decoded(Read.self, #"{"_tag":"value","id":1}"#), .value(id: 1))
    }

    @Test func writesANestedPayloadContainer() throws {
        expectNoDifference(
            try json(Branch.grown(Nested(list: "leaves", object: "parts"), number: 1), using: JSONEncoder(outputFormatting: .sortedKeys)),
            #"{"_tag":"grown","leaves":[7],"number":1,"parts":{"size":8}}"#)
    }

    // --- [REFUSALS]

    @Test(arguments: [[:], ["a": "b"], ["_tag": "mapped"]] as [[String: String]]) func refusesAPayloadKeyItsCaseWrites(payload: [String: String]) throws {
        switch payload["_tag"] {
        case nil: expectNoDifference(try decoded(Event.self, json(Event.mapped(payload))), .mapped(payload))
        case .some:
            let failure = #expect(throws: EncodingError.self) { try json(Event.mapped(payload)) }
            switch failure {
            case .invalidValue(_, let context): expectNoDifference(context.codingPath.map(\.stringValue), ["_tag"])
            default: Issue.record("Expected a refused value, found \(String(describing: failure))")
            }
        }
    }

    @Test(arguments: [("_tag", "parts"), ("leaves", "number"), ("_tag", "number")] as [(StringCodingKey, StringCodingKey)]) func refusesANestedPayloadContainerUnderAKeyItsCaseWrites(
        list: StringCodingKey, object: StringCodingKey
    ) { #expect(throws: EncodingError.self) { try JSONEncoder().encode(Branch.grown(Nested(list: list, object: object), number: 1)) } }

    @Test func refusesTheFieldsOfASuperclassUnderAKeyItsCaseWrites() { #expect(throws: EncodingError.self) { try JSONEncoder().encode(Wood.grown(Tree(), super: 1)) } }

    @Test func hidesTheTagFromAPayload() {
        let failure = #expect(throws: DecodingError.self) { try decoded(Tagless.self, #"{"_tag":"held"}"#) }
        switch failure {
        case .keyNotFound(let key, _): expectNoDifference(key.stringValue, "_tag")
        default: Issue.record("Expected a missing key, found \(String(describing: failure))")
        }
    }

    @Test(
        arguments: [
            (.scalar(7, _0: 1), #"{"_tag":"scalar","_0":1}"#), (.list([7], _0: [1]), #"{"_tag":"list","_0":[1]}"#),
            (.date(Date(timeIntervalSinceReferenceDate: 0), _0: Date(timeIntervalSinceReferenceDate: 0)), #"{"_tag":"date","_0":0}"#)
        ] as [(ReservedPosition, String)]) private func refusesExplicitKeysCollidingWithPositions(value: ReservedPosition, source: String)
    {
        #expect(throws: EncodingError.self) { try json(value) }
        #expect(throws: DecodingError.self) { try decoded(ReservedPosition.self, source) }
    }

    @Test func refusesAnUnknownTag() {
        let failure = #expect(throws: DecodingError.self) { try decoded([Event].self, #"[{"_tag":"closed"},{"_tag":"unknown"}]"#) }
        switch failure {
        case .dataCorrupted(let context): expectNoDifference(context.codingPath.last?.stringValue, "_tag")
        default: Issue.record("Expected corrupted data, found \(String(describing: failure))")
        }
    }
}

struct DecodingTests {
    @Test func infersAFieldAndReadsAMissingOptionalAsNone() throws {
        struct Window: Decodable, Equatable {
            enum CodingKeys: CodingKey { case id, title }

            let id: Int
            let title: String?

            init(id: Int, title: String?) { (self.id, self.title) = (id, title) }

            init(from decoder: any Decoder) throws {
                let fields = try decoder.container(keyedBy: CodingKeys.self)
                try self.init(id: fields.decode(forKey: .id), title: fields.decode(forKey: .title))
            }
        }
        expectNoDifference(try decoded([Window].self, #"[{"id":1,"title":"a"},{"id":2},{"id":3,"title":null}]"#), [Window(id: 1, title: "a"), Window(id: 2, title: nil), Window(id: 3, title: nil)])
        #expect(throws: DecodingError.self) { try decoded(Window.self, #"{"title":"a"}"#) }
    }

    @Test func keepsAnUnknownRawValue() throws {
        let text = #"["left","up"]"#
        let read = try decoded([OpenEnum<Direction>].self, text)
        expectNoDifference(read, [.known(.left), .unknown("up")])
        expectNoDifference(try json(read), text)
        let fields = #"{"left":1,"up":2}"#
        let values: [OpenEnum<Direction>: Int] = [.known(.left): 1, .unknown("up"): 2]
        expectNoDifference(try json(values), fields)
        expectNoDifference(try decoded([OpenEnum<Direction>: Int].self, fields), values)
    }

    @Test func readsOneElementOrAList() throws {
        let text = #"["a",["b","c"],[]]"#
        let values: [OneOrMany<String>] = [.init(["a"]), .init(["b", "c"]), .init([])]
        expectNoDifference(try decoded([OneOrMany<String>].self, text), values)
        expectNoDifference(try decoded([OneOrMany<Int?>].self, "[null,[null,1]]").map(\.elements), [[nil], [nil, 1]])
        expectNoDifference(try json(values), text)
        let elementFailure = #expect(throws: DecodingError.self) { try decoded(OneOrMany<Int>.self, #"[1,"bad"]"#) }
        switch elementFailure {
        case .typeMismatch(_, let context): expectNoDifference(context.codingPath.map(\.intValue), [1])
        default: Issue.record("Expected element type mismatch at index 1, found \(String(describing: elementFailure))")
        }

        struct SiblingMismatch: Decodable {
            init(from _: any Decoder) throws { throw DecodingError.typeMismatch(Int.self, .init(codingPath: [StringCodingKey("sibling")], debugDescription: "Mismatch at sibling key")) }
        }

        struct EqualDepthProbe: Decodable {
            let value: SiblingMismatch?

            init(from decoder: any Decoder) throws {
                let fields = try decoder.container(keyedBy: StringCodingKey.self)
                let box = try fields.superDecoder(forKey: "item")
                value = try box.singleValueContainer().decodeIfMatching(SiblingMismatch.self)
            }
        }
        let siblingFailure = #expect(throws: DecodingError.self) { try decoded(EqualDepthProbe.self, #"{"item":1}"#) }
        switch siblingFailure {
        case .typeMismatch(_, let context): expectNoDifference(context.codingPath.map(\.stringValue), ["sibling"])
        default: Issue.record("Expected equal-depth sibling mismatch, found \(String(describing: siblingFailure))")
        }
    }
}
