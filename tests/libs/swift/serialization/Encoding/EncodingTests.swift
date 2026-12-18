internal import AsyncAlgorithms
internal import CasePathsCore
internal import CustomDump
internal import Encoding
internal import Foundation
internal import PropertyBased
import Search
internal import TestSupport
internal import Testing

// --- [TYPES] ---------------------------------------------------------------------------

private enum NonCodableTag {}

// --- [MODELS] --------------------------------------------------------------------------

private struct Numbered: Codable, Equatable, Sendable { let number: Int }

private struct OptionalFieldsKnown: Codable, Equatable, Sendable {
    let a: Int
    let b: Int?
}

private struct FirstNameKnown: Codable, Equatable, Sendable {
    let firstName: String
    let middleName: String?
}

private struct SnakeCaseKnown: Codable, Equatable, Sendable {
    enum CodingKeys: String, CodingKey { case firstName, middleName }

    let firstName: String
    let middleName: String?
}

private struct ExplicitSnakeKnown: Codable, Equatable, Sendable {
    private enum CodingKeys: String, CodingKey {
        case firstName = "first_name"
        case middleName = "middle_name"
    }

    let firstName: String
    let middleName: String?
}

private struct TwoOptionalsKnown: Codable, Equatable, Sendable {
    let b: Int?
    let c: Int?
}

private struct ContainsCheckKnown: Codable, Equatable, Sendable {
    let a: Int
    let extra: Int?

    private enum CodingKeys: String, CodingKey { case a, extra }

    init(a: Int, extra: Int?) {
        self.a = a
        self.extra = extra
    }

    init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        a = try fields.decode(Int.self, forKey: .a)
        _ = fields.contains(.extra)
        extra = nil
    }

    func encode(to encoder: any Encoder) throws {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encode(a, forKey: .a)
    }
}

@TaggedEncodable @TaggedDecodable private enum CaseDependentKnown: Equatable, Sendable {
    case alpha(x: Int)
    case beta(y: Int)
}

private struct WideOptionalKnown: Codable, Equatable, Sendable {
    let signed: Int128
    let unsigned: UInt128
    let optionalSigned: Int128?
    let optionalUnsigned: UInt128?
}

private struct Matched: Decodable {
    let number: Double?

    init(from decoder: any Decoder) throws { number = try decoder.singleValueContainer().decodeIfMatching(Double.self) }
}

private struct MatchedStringList: Decodable {
    let items: [String]?

    init(from decoder: any Decoder) throws { items = try decoder.singleValueContainer().decodeIfMatching([String].self) }
}

private struct Stamp: Encodable {
    let path: String
    let at: Date
}

private enum Role: String, Sendable { case button = "AXButton" }

@TaggedEncodable @TaggedDecodable private enum Event: Equatable {
    case opened(Numbered)
    case moved(window: Int, title: String?, extra: Int?)
    case prompting(default: Int?, cancel: Int?)
    case colliding(encoder: String, fields: [Int], tag: Bool)
    case closed
    case `default`
}

@TaggedEncodable @TaggedDecodable private enum ConditionalEvent: Equatable {
    case common(id: Int)
    #if os(macOS)
        case macEvent(id: Int, label: String?)
        case overloaded(value: Int)
    #else
        case otherEvent(flag: Bool)
        case overloaded(value: String)
    #endif
    #if true
        case activeBranch(Numbered)
        case siblingKeyEvent(id: Int)
    #endif
}

@TaggedEncodable private enum InactiveConditionalEvent {
    #if false
        case dormant(Int)
    #endif
}

@TaggedEncodable private enum EmptyTaggedEvent {}

public enum PublicExtensionTaggedHost: Sendable {}

extension PublicExtensionTaggedHost {
    #if true
        @TaggedEncodable @TaggedDecodable public enum Nested: Equatable, Sendable { case ping(id: Int) }
    #endif
}

package enum PackageExtensionTaggedHost {}

extension PackageExtensionTaggedHost { @TaggedEncodable @TaggedDecodable package enum Nested: Equatable { case pong(name: String) } }

@TaggedEncodable @TaggedDecodable private enum GenericEvent<Value: Equatable, Phantom>: Equatable { case entry(value: Value) }

@TaggedCodable private enum PlatformTagged<Payload: Equatable>: Equatable {
    #if os(macOS)
        case item(value: Payload)
    #else
        case item(value: String)
    #endif
    case empty
}

private struct TaggedCollisionPayload: Encodable, Equatable {
    private enum CodingKeys: String, CodingKey { case tag = "_tag" }

    let tag: String
}

private struct AllowedNestedChildTagPayload: Codable, Equatable { let child: Event }

private struct NestedKeyedTagPayload: Encodable {
    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: StringCodingKey.self)
        var nested = container.nestedContainer(keyedBy: StringCodingKey.self, forKey: .tag)
        try nested.encode("spoof", forKey: "child")
    }
}

private struct UnusedNestedKeyedTagPayload: Encodable {
    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: StringCodingKey.self)
        _ = container.nestedContainer(keyedBy: StringCodingKey.self, forKey: .tag)
    }
}

private struct NestedUnkeyedTagPayload: Encodable {
    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: StringCodingKey.self)
        var nested = container.nestedUnkeyedContainer(forKey: .tag)
        try nested.encode("spoof")
    }
}

private struct SuperTagPayload: Encodable {
    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: StringCodingKey.self)
        try "spoof".encode(to: container.superEncoder(forKey: .tag))
    }
}

private struct EmptyContainerlessPayload: Encodable { func encode(to _: any Encoder) throws {} }

@TaggedEncodable private enum CollisionEvent {
    case payload(TaggedCollisionPayload)
    case nestedKeyed(NestedKeyedTagPayload)
    case unusedNestedKeyed(UnusedNestedKeyedTagPayload)
    case nestedUnkeyed(NestedUnkeyedTagPayload)
    case superTag(SuperTagPayload)
    case containerless(EmptyContainerlessPayload)
    case childObject(AllowedNestedChildTagPayload)
    case array([Int])
    case scalar(Int)
}

@TaggedEncodable @TaggedDecodable private enum StringDictEvent: Equatable {
    case map([String: String])
    case array([Int])
}

@MainActor @TaggedEncodable @TaggedDecodable private enum IsolatedTagged: Equatable { case ping(code: Int) }

private struct NonFiniteSample: Encodable {
    let double: Double
    let float: Float
    let nested: [Double]
    let at: Date
}

private struct WideIntSample: Codable, Equatable {
    let signed: Int128
    let unsigned: UInt128
}

private struct SampleError: ModuleError {
    @ErrorReason enum Reason {
        case failed(Int)
        case unmatched(SearchError)
    }

    let reason: Reason
    let recoverySuggestion: String?

    init(_ reason: Reason, recoverySuggestion: String? = nil) { (self.reason, self.recoverySuggestion) = (reason, recoverySuggestion) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

struct HexTests {
    @Test func roundTrip() async {
        await propertyCheck(
            input: Gen<UInt8>.value().array(of: 0...64), Gen.bool,
            perform: { bytes, uppercase in
                let letterCase: Hex.Case = uppercase ? .upper : .lower
                expectNoDifference(try Hex.decode(Hex.encode(bytes, letterCase: letterCase)), bytes)
            }, sourceLocation: #Testing::sourceLocation)
    }

    @Test(arguments: [("", ""), ("f", "66"), ("fo", "666F"), ("foo", "666F6F"), ("foob", "666F6F62"), ("fooba", "666F6F6261"), ("foobar", "666F6F626172")] as [(String, String)])
    func matchesTheBase16Vectors(text: String, hex: String) {
        expectNoDifference(Hex.encode(Array(text.utf8), letterCase: .upper), hex)
        let bytes = sequence(state: text.utf8.makeIterator()) { iterator in iterator.next() }
        expectNoDifference(Hex.encode(bytes), hex.lowercased())
        expectNoDifference(try Hex.decode(hex.lowercased()), Array(text.utf8))
    }

    @Test func refusesNonHexText() {
        let odd = #expect(throws: CodingError.self) { try Hex.decode("0") }
        let stray = #expect(throws: CodingError.self) { try Hex.decode("0g") }
        let wide = #expect(throws: CodingError.self) { try Hex.decode("\u{FF21}\u{FF22}") }
        expectNoDifference(odd?.reason.oddLength, 1)
        expectNoDifference(stray?.reason.unexpectedByte?.0, UInt8(ascii: "g"))
        expectNoDifference(stray?.reason.unexpectedByte?.offset, 1)
        expectNoDifference(wide?.reason.unexpectedByte?.0, 0xEF)
        expectNoDifference(wide?.reason.unexpectedByte?.offset, 0)
    }
}

struct JSONValueTests {
    @Test func decodesEveryKindPreservingDictionaryKeys() throws {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let text = Data(#"{"a":null,"b":[true,1.5,"x",[2],{"empty_list":[]}],"d":{"e":"f"}}"#.utf8)
        expectNoDifference(
            try decoder.decode(JSONValue.self, from: text),
            .object(["a": .null, "b": .array([.bool(true), .number(1.5), .string("x"), .array([.integer(2)]), .object(["empty_list": .array([])])]), "d": .object(["e": .string("f")])]))
    }

    @Test func encodesEveryKind() throws {
        let value: JSONValue = .array([.null, .bool(false), .number(-3), .string("é"), .array([.array([])]), .object(["k": .array([.null])])])
        expectNoDifference(String(data: try JSONEncoder().encode(value), encoding: .utf8), #"[null,false,-3,"é",[[]],{"k":[null]}]"#)
    }

    @Test func preservesSignedAndUnsignedIntegerPrecision() throws {
        let precise: Int128 = 9_007_199_254_740_993
        let json = "[\(Int64.min),\(precise),\(Int64.max),\(UInt64.max),\(Int128.min),\(Int128.max),\(UInt128.max)]"
        let decoded = try JSONDecoder().decode(JSONValue.self, from: Data(json.utf8))
        expectNoDifference(
            decoded,
            .array([
                .integer(Int128(Int64.min)), .integer(precise), .integer(Int128(Int64.max)), .unsignedInteger(UInt128(UInt64.max)), .integer(Int128.min), .integer(Int128.max),
                .unsignedInteger(UInt128.max)
            ]))
        let reencoded = String(data: try JSONEncoder().encode(decoded), encoding: .utf8)
        expectNoDifference(reencoded, json)
    }

    @Test(arguments: [("[", "[]", "]"), (#"{"entry":"#, "{}", "}")]) func refusesNestingDeeperThanOneHundredTwentyEightLevels(prefix: String, leaf: String, suffix: String) throws {
        let text = String(repeating: prefix, count: 127) + leaf + String(repeating: suffix, count: 127)
        _ = try JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))
        let error = try #require(throws: DecodingError.self) { try JSONDecoder().decode(JSONValue.self, from: Data((prefix + text + suffix).utf8)) }
        switch error {
        case .dataCorrupted(let context): expectNoDifference(context.codingPath.count, 128)
        default: Issue.record("Nesting of 129 levels refused as \(error) in place of dataCorrupted")
        }
    }

    @Test func decodesOnlyATopLevelMatchingTypeWithoutSwallowingNestedTypeMismatch() throws {
        expectNoDifference(try JSONDecoder().decode([Matched].self, from: Data(#"[1.5,"x",true,[2],{}]"#.utf8)).map(\.number), [1.5, nil, nil, nil, nil])
        switch #expect(throws: DecodingError.self, performing: { try JSONDecoder().decode([Matched].self, from: Data("[null]".utf8)) }) {
        case .valueNotFound, nil: break
        case let error?: Issue.record("null refused as \(error) in place of valueNotFound")
        }

        expectNoDifference(try JSONDecoder().decode(MatchedStringList.self, from: Data(#""not-an-array""#.utf8)).items, nil)
        switch #expect(throws: DecodingError.self, performing: { try JSONDecoder().decode(MatchedStringList.self, from: Data("[1,2]".utf8)) }) {
        case .typeMismatch, nil: break
        case let error?: Issue.record("inner element mismatch refused as \(error) in place of typeMismatch")
        }
    }

    @Test func keepsUnknownSpellings() throws {
        let read = try JSONDecoder().decode([Lenient<Role>].self, from: Data(#"["AXButton","AXSplitter"]"#.utf8))
        expectNoDifference(read.map(\.rawValue), ["AXButton", "AXSplitter"])
        expectNoDifference(read.map { role in role == .known(.button) }, [true, false])
    }

    @Test func keepsFieldsBesideKnownKeysDropsClearedOptionalsPreservesUnrelatedSnakeCaseAndMatchesConstructedOwnership() throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys

        let document = try JSONDecoder().decode(JSONDocument<Numbered>.self, from: Data(#"{"number":1,"extra":"kept"}"#.utf8))
        expectNoDifference(document.fields, ["number": .integer(1), "extra": .string("kept")])
        expectNoDifference(document.known, Numbered(number: 1))

        let prior = try JSONDecoder().decode(JSONDocument<OptionalFieldsKnown>.self, from: Data(#"{"a":1,"b":2,"extra":3}"#.utf8))
        let updated = prior.replacingKnown(OptionalFieldsKnown(a: 1, b: nil))
        expectNoDifference(String(decoding: try encoder.encode(updated), as: UTF8.self), #"{"a":1,"extra":3}"#)

        var mutated = prior
        mutated.known = OptionalFieldsKnown(a: 1, b: nil)
        expectNoDifference(String(decoding: try encoder.encode(mutated), as: UTF8.self), #"{"a":1,"extra":3}"#)

        let constructed = JSONDocument(fields: ["number": .integer(99), "extra": .string("kept")], known: Numbered(number: 1))
        expectNoDifference(String(decoding: try encoder.encode(constructed), as: UTF8.self), #"{"extra":"kept","number":1}"#)

        let constructedCleared = JSONDocument(fields: ["a": .integer(1), "b": .integer(2), "extra": .integer(3)], known: OptionalFieldsKnown(a: 1, b: nil))
        expectNoDifference(String(decoding: try encoder.encode(constructedCleared), as: UTF8.self), #"{"a":1,"extra":3}"#)

        let independentSnake = JSONDocument(
            fields: ["firstName": .string("Ada"), "first_name": .string("independent"), "middleName": .string("Byron")], known: FirstNameKnown(firstName: "Grace", middleName: nil))
        expectNoDifference(String(decoding: try encoder.encode(independentSnake), as: UTF8.self), #"{"firstName":"Grace","first_name":"independent"}"#)

        let decodedIndependentSnake = try JSONDecoder().decode(JSONDocument<FirstNameKnown>.self, from: Data(#"{"firstName":"Ada","first_name":"independent","middleName":"Byron"}"#.utf8))
        expectNoDifference(
            String(decoding: try encoder.encode(decodedIndependentSnake.replacingKnown(FirstNameKnown(firstName: "Grace", middleName: nil))), as: UTF8.self),
            #"{"firstName":"Grace","first_name":"independent"}"#)

        let explicitSnake = try JSONDecoder().decode(JSONDocument<ExplicitSnakeKnown>.self, from: Data(#"{"first_name":"Ada","middle_name":"Byron","extra_note":"kept"}"#.utf8))
        expectNoDifference(
            String(decoding: try encoder.encode(explicitSnake.replacingKnown(ExplicitSnakeKnown(firstName: "Grace", middleName: nil))), as: UTF8.self), #"{"extra_note":"kept","first_name":"Grace"}"#)

        let snakeDecoder = JSONDecoder()
        let snakeEncoder = JSONEncoder()
        snakeEncoder.outputFormatting = .sortedKeys
        snakeEncoder.keyEncodingStrategy = .convertToSnakeCase
        let snakeKeys = try JSONDocument<SnakeCaseKnown>.Keys([SnakeCaseKnown.CodingKeys.firstName: .init("first_name"), .middleName: .init("middle_name", aliases: ["MIDDLE_name"])])
        let snakeDoc = try snakeDecoder.decode(
            JSONDocument<SnakeCaseKnown>.self, from: Data(#"{"first_name":"Ada","MIDDLE_name":"Byron","extra_note":"kept","preserveME":true}"#.utf8), configuration: snakeKeys)
        expectNoDifference(
            String(decoding: try snakeEncoder.encode(snakeDoc.replacingKnown(SnakeCaseKnown(firstName: "Grace", middleName: nil))), as: UTF8.self),
            #"{"extra_note":"kept","first_name":"Grace","preserveME":true}"#)
        var mutatedSnake = snakeDoc
        mutatedSnake.known = SnakeCaseKnown(firstName: "Grace", middleName: nil)
        expectNoDifference(String(decoding: try snakeEncoder.encode(mutatedSnake, configuration: snakeKeys), as: UTF8.self), #"{"extra_note":"kept","first_name":"Grace","preserveME":true}"#)

        let wideJSON = Data(#"{"signed":170141183460469231731687303715884105727,"unsigned":340282366920938463463374607431768211455,"optionalSigned":-9,"extra":"ok"}"#.utf8)
        let wideDoc = try JSONDecoder().decode(JSONDocument<WideOptionalKnown>.self, from: wideJSON)
        expectNoDifference(wideDoc.known, WideOptionalKnown(signed: Int128.max, unsigned: UInt128.max, optionalSigned: -9, optionalUnsigned: nil))

        let decodedContains = try JSONDecoder().decode(JSONDocument<ContainsCheckKnown>.self, from: Data(#"{"a":1,"extra":99}"#.utf8))
        let constructedContains = JSONDocument(fields: ["a": .integer(1), "extra": .integer(99)], known: ContainsCheckKnown(a: 1, extra: nil))
        expectNoDifference(String(decoding: try encoder.encode(decodedContains), as: UTF8.self), #"{"a":1,"extra":99}"#)
        expectNoDifference(String(decoding: try encoder.encode(constructedContains), as: UTF8.self), #"{"a":1,"extra":99}"#)

        let caseDoc = try JSONDecoder().decode(JSONDocument<CaseDependentKnown>.self, from: Data(#"{"_tag":"alpha","x":1,"extra":9}"#.utf8))
        let switchedCase = caseDoc.replacingKnown(.beta(y: 2))
        expectNoDifference(String(decoding: try encoder.encode(switchedCase), as: UTF8.self), #"{"_tag":"beta","extra":9,"x":1,"y":2}"#)

        let wrongTypedFirstOptional = JSONDocument(fields: ["b": .string("wrong"), "c": .integer(9), "extra": .integer(1)], known: TwoOptionalsKnown(b: nil, c: nil))
        expectNoDifference(String(decoding: try encoder.encode(wrongTypedFirstOptional), as: UTF8.self), #"{"extra":1}"#)
    }
}

struct CaseEncodingTests {
    @Test func tagsEachValueWithItsCaseBesideItsFieldsOmitsAbsentOnesAndEscapesKeywords() async throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let events: [Event] = [
            .opened(Numbered(number: 3)), .moved(window: 7, title: "Untitled", extra: 9), .moved(window: 7, title: nil, extra: nil), .prompting(default: 5, cancel: nil),
            .colliding(encoder: "a", fields: [1, 2], tag: true), .closed, .default
        ]
        let encoded = try encoder.encode(events)
        expectNoDifference(
            String(data: encoded, encoding: .utf8),
            #"[{"_tag":"opened","number":3},{"_tag":"moved","extra":9,"title":"Untitled","window":7},{"_tag":"moved","window":7},{"_tag":"prompting","default":5},{"_tag":"colliding","encoder":"a","fields":[1,2],"tag":true},{"_tag":"closed"},{"_tag":"default"}]"#
        )
        let decoded = try JSONDecoder().decode([Event].self, from: encoded)
        expectNoDifference(decoded, events)

        let conditional: [ConditionalEvent] = [.common(id: 1), .macEvent(id: 2, label: "hi"), .overloaded(value: 3), .activeBranch(Numbered(number: 9)), .siblingKeyEvent(id: 12)]
        let conditionalEncoded = try encoder.encode(conditional)
        expectNoDifference(
            String(data: conditionalEncoded, encoding: .utf8),
            #"[{"_tag":"common","id":1},{"_tag":"macEvent","id":2,"label":"hi"},{"_tag":"overloaded","value":3},{"_tag":"activeBranch","number":9},{"_tag":"siblingKeyEvent","id":12}]"#)
        expectNoDifference(try JSONDecoder().decode([ConditionalEvent].self, from: conditionalEncoded), conditional)

        let publicNested = PublicExtensionTaggedHost.Nested.ping(id: 7)
        let publicEncoded = try encoder.encode(publicNested)
        expectNoDifference(String(decoding: publicEncoded, as: UTF8.self), #"{"_tag":"ping","id":7}"#)
        expectNoDifference(try JSONDecoder().decode(PublicExtensionTaggedHost.Nested.self, from: publicEncoded), publicNested)

        let packageNested = PackageExtensionTaggedHost.Nested.pong(name: "ok")
        let packageEncoded = try encoder.encode(packageNested)
        expectNoDifference(String(decoding: packageEncoded, as: UTF8.self), #"{"_tag":"pong","name":"ok"}"#)
        expectNoDifference(try JSONDecoder().decode(PackageExtensionTaggedHost.Nested.self, from: packageEncoded), packageNested)

        let generic: GenericEvent<String, NonCodableTag> = .entry(value: "hello")
        let genericEncoded = try encoder.encode(generic)
        expectNoDifference(String(data: genericEncoded, encoding: .utf8), #"{"_tag":"entry","value":"hello"}"#)
        expectNoDifference(try JSONDecoder().decode(GenericEvent<String, NonCodableTag>.self, from: genericEncoded), generic)

        #expect(throws: EncodingError.self) { try encoder.encode(CollisionEvent.payload(TaggedCollisionPayload(tag: "fake"))) }
        #expect(throws: EncodingError.self) { try encoder.encode(CollisionEvent.nestedKeyed(NestedKeyedTagPayload())) }
        #expect(throws: EncodingError.self) { try encoder.encode(CollisionEvent.unusedNestedKeyed(UnusedNestedKeyedTagPayload())) }
        #expect(throws: EncodingError.self) { try encoder.encode(CollisionEvent.nestedUnkeyed(NestedUnkeyedTagPayload())) }
        #expect(throws: EncodingError.self) { try encoder.encode(CollisionEvent.superTag(SuperTagPayload())) }
        #expect(throws: EncodingError.self) { try encoder.encode(CollisionEvent.containerless(EmptyContainerlessPayload())) }
        #expect(throws: EncodingError.self) { try encoder.encode(CollisionEvent.array([])) }
        #expect(throws: EncodingError.self) { try encoder.encode(CollisionEvent.array([1, 2])) }
        #expect(throws: EncodingError.self) { try encoder.encode(CollisionEvent.scalar(42)) }

        let nestedChildTag = CollisionEvent.childObject(AllowedNestedChildTagPayload(child: .closed))
        expectNoDifference(String(decoding: try encoder.encode(nestedChildTag), as: UTF8.self), #"{"_tag":"childObject","child":{"_tag":"closed"}}"#)

        let dictEvent = StringDictEvent.map(["a": "b"])
        let dictEncoded = try encoder.encode(dictEvent)
        expectNoDifference(String(decoding: dictEncoded, as: UTF8.self), #"{"_tag":"map","a":"b"}"#)
        expectNoDifference(try JSONDecoder().decode(StringDictEvent.self, from: dictEncoded), dictEvent)
        #expect(throws: EncodingError.self) { try encoder.encode(StringDictEvent.map(["_tag": "spoof", "a": "b"])) }
        #expect(throws: DecodingError.self) { try JSONDecoder().decode(StringDictEvent.self, from: Data(#"{"_tag":"array"}"#.utf8)) }

        let isolated = IsolatedTagged.ping(code: 42)
        let isolatedData = try encoder.encode(isolated)
        expectNoDifference(String(data: isolatedData, encoding: .utf8), #"{"_tag":"ping","code":42}"#)
        let decodedIsolated = try JSONDecoder().decode(IsolatedTagged.self, from: isolatedData)
        await MainActor.run { expectNoDifference(decodedIsolated, isolated) }

        #expect(throws: DecodingError.self) { try JSONDecoder().decode(Event.self, from: Data(#"{"_tag":"unknown"}"#.utf8)) }
    }

    @Test func roundTripsTaggedCodableWithConditionalBranchesAndGenerics() throws {
        let encoder = JSONEncoder(outputFormatting: [.sortedKeys, .withoutEscapingSlashes])
        let encodedItem = try encoder.encode(PlatformTagged<Int>.item(value: 7))
        expectNoDifference(String(data: encodedItem, encoding: .utf8), #"{"_tag":"item","value":7}"#)
        expectNoDifference(try JSONDecoder().decode(PlatformTagged<Int>.self, from: encodedItem), .item(value: 7))
        let encodedEmpty = try encoder.encode(PlatformTagged<Int>.empty)
        expectNoDifference(String(data: encodedEmpty, encoding: .utf8), #"{"_tag":"empty"}"#)
        expectNoDifference(try JSONDecoder().decode(PlatformTagged<Int>.self, from: encodedEmpty), .empty)
    }

    @Test func encodesResultsAsBareSuccessUsingEncoderStrategiesOrDollarError() throws {
        let encoder = JSONEncoder(outputFormatting: [.sortedKeys, .withoutEscapingSlashes], dateEncodingStrategy: .fractionalISO8601)
        let ok = try encoder.encode(EncodedResult(Result<Numbered, SampleError>.success(Numbered(number: 4))))
        expectNoDifference(String(data: ok, encoding: .utf8), #"{"number":4}"#)

        let dateOk = try encoder.encode(EncodedResult(Result<Date, SampleError>.success(Date(timeIntervalSince1970: 0.25))))
        expectNoDifference(String(data: dateOk, encoding: .utf8), #""1970-01-01T00:00:00.250Z""#)

        let failed = try encoder.encode(EncodedResult(Result<Numbered, SampleError>.failure(SampleError(.failed(2), recoverySuggestion: "retry"))))
        expectNoDifference(String(data: failed, encoding: .utf8), #"{"$error":{"_tag":"SampleError","message":"failed 2","reason":"failed","recoverySuggestion":"retry","values":["2"]}}"#)
    }

    @Test func capsEncodedErrorCausesAtDepthTwoAndHoistsShallowestSearchErrorEvenAfterWideDepthOne() throws {
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()
        let deep = (0..<3).reversed().reduce(ChainedError(label: "d3", underlying: nil)) { cause, depth in ChainedError(label: "d\(depth)", underlying: cause) }
        let decoded = try decoder.decode(JSONValue.self, from: encoder.encode(EncodedError(error: deep)))
        let name = JSONValue.string(String(reflecting: ChainedError.self))
        let expected: JSONValue = .object([
            "name": name, "message": .string("d0"), "cause": .object(["name": name, "message": .string("d1"), "cause": .object(["name": name, "message": .string("d2")])])
        ])
        expectNoDifference(decoded, expected)

        let shallowMiss = SearchError(subject: "window", reason: .missing, query: "OK", candidates: ["Settings"])
        let deepMiss = SearchError(subject: "button", reason: .missing, query: "NO", candidates: ["Cancel", "Save"])
        let earlierBranch = ChainedError(label: "Inspect toolbar", underlying: deepMiss)
        let competing = MultiCauseError(causes: [earlierBranch, shallowMiss], description: "Locate the active window")
        let hoisted = try decoder.decode(JSONValue.self, from: encoder.encode(EncodedError(error: competing)))
        expectNoDifference(
            hoisted,
            .object([
                "_tag": .string("SearchError"), "reason": .object(["_tag": .string("Missing")]), "subject": .string("window"), "query": .string("OK"), "candidates": .array([.string("Settings")]),
                "message": .string("Locate the active window")
            ]))

        let leaves = (0..<64).map { index in ChainedError(label: "No match in item \(index)", underlying: nil) }
        let wideRoot = MultiCauseError(causes: leaves + [earlierBranch], description: "Locate the toolbar button")
        let wideHoisted = try decoder.decode(JSONValue.self, from: encoder.encode(EncodedError(error: wideRoot, causes: .hoist)))
        expectNoDifference(
            wideHoisted,
            .object([
                "_tag": .string("SearchError"), "reason": .object(["_tag": .string("Missing")]), "subject": .string("button"), "query": .string("NO"),
                "candidates": .array([.string("Cancel"), .string("Save")]), "message": .string("Locate the toolbar button")
            ]))
    }

    @Test func nestsSearchLeavesWithoutChangingTheStatedErrorOrItsDepthLimit() throws {
        let miss = SearchError(subject: "button", reason: .ambiguous, candidates: ["A", "B"])
        let error = SampleError(.unmatched(miss), recoverySuggestion: "choose")
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()
        let message = "Multiple button, candidates: A and B"
        let expected: JSONValue = .object([
            "_tag": .string("SampleError"), "reason": .string("unmatched"), "message": .string("unmatched \(message)"), "recoverySuggestion": .string("choose"),
            "values": .array([.string(message)]),
            "cause": .object([
                "_tag": .string("SearchError"), "reason": .object(["_tag": .string("Ambiguous")]), "message": .string(message), "subject": .string("button"),
                "candidates": .array([.string("A"), .string("B")])
            ])
        ])
        let nested = try decoder.decode(JSONValue.self, from: encoder.encode(EncodedError(error: error, causes: .nest)))
        expectNoDifference(nested, expected)

        let wrapped = ChainedError(label: "outer", underlying: error)
        let depthTwo = try decoder.decode(JSONValue.self, from: encoder.encode(EncodedError(error: wrapped, causes: .nest)))
        expectNoDifference(depthTwo, .object(["name": .string(String(reflecting: ChainedError.self)), "message": .string("outer"), "cause": expected]))
    }
}

struct JSONLinesTests {
    @Test(
        arguments: [(["{}\n\n[1]\n\"tail\""], ["{}", "", "[1]", "\"tail\""]), (["{}\n"], ["{}"]), ([""], []), (["{\"a\":", "1}\n{\"b\"", ":2}\n\"end\""], ["{\"a\":1}", "{\"b\":2}", "\"end\""])]
            as [([String], [String?])]) func splitsAtNewlinesAcrossChunkBoundaries(chunks: [String], expected: [String?]) async throws
    {
        let lines = try await JSONLines.chunks(chunks.map { text in Data(text.utf8) }.async).reduce(into: [String?]()) { collected, line in collected.append(String(data: line, encoding: .utf8)) }
        expectNoDifference(lines, expected)
    }

    @Test func refusesLinesExceedingMaxBytes() async throws {
        let overflow = await #expect(throws: CodingError.self) { _ = try await JSONLines.chunks([Data("12345\n".utf8)].async, maxBytes: 4).reduce(0) { count, _ in count + 1 } }
        expectNoDifference(overflow?.reason.lineOverflow, 4)
    }

    @Test func writesOneSortedLineWithFractionalSecondDatesAndRefusesPrettyPrintedAndInvalidUTF8() throws {
        let encoder = JSONEncoder(outputFormatting: [.sortedKeys, .withoutEscapingSlashes], dateEncodingStrategy: .fractionalISO8601)
        let line = try JSONLines.encode(Stamp(path: "a/b", at: Date(timeIntervalSince1970: 0.25)), using: encoder)
        expectNoDifference(String(data: line, encoding: .utf8), "{\"at\":\"1970-01-01T00:00:00.250Z\",\"path\":\"a/b\"}\n")
        expectNoDifference(try JSONLines.decode(Numbered.self, from: Data("{\"number\":7}\n".utf8)), Numbered(number: 7))

        let prettyEncoder = JSONEncoder(outputFormatting: .withoutEscapingSlashes)
        prettyEncoder.outputFormatting = [.prettyPrinted]
        let pretty = #expect(throws: CodingError.self) { try JSONLines.encode(Numbered(number: 1), using: prettyEncoder) }
        expectNoDifference(pretty?.reason.is(\.prettyPrinted), true)

        let malformedUnreadUTF8 = Data(Array("{\"number\":1,\"unread\":\"".utf8) + [0xFF, 0xFE] + Array("\"}\n".utf8))
        let malformed = #expect(throws: CodingError.self) { try JSONLines.decode(Numbered.self, from: malformedUnreadUTF8) }
        expectNoDifference(malformed?.reason.is(\.invalidUTF8), true)
    }

    @Test func coercesNonFiniteFloatsAndDoublesToZeroAndForwardsWideIntegers() throws {
        let encoder = JSONEncoder(outputFormatting: [.sortedKeys, .withoutEscapingSlashes], dateEncodingStrategy: .fractionalISO8601)
        let line = try JSONLines.encode(FiniteFloatEncoder(NonFiniteSample(double: .infinity, float: .nan, nested: [-.infinity, 1.5], at: Date(timeIntervalSince1970: 0))), using: encoder)
        expectNoDifference(String(data: line, encoding: .utf8), "{\"at\":\"1970-01-01T00:00:00.000Z\",\"double\":0,\"float\":0,\"nested\":[0,1.5]}\n")
        expectNoDifference(String(data: try encoder.encode(FiniteFloatEncoder(Double.nan)), encoding: .utf8), "0")
        expectNoDifference(String(data: try encoder.encode(FiniteFloatEncoder([Float.infinity, 2.5])), encoding: .utf8), "[0,2.5]")

        let wide = WideIntSample(signed: Int128.max, unsigned: UInt128.max)
        expectNoDifference(
            String(data: try encoder.encode(FiniteFloatEncoder(wide)), encoding: .utf8), #"{"signed":170141183460469231731687303715884105727,"unsigned":340282366920938463463374607431768211455}"#)
        expectNoDifference(String(data: try encoder.encode(FiniteFloatEncoder([Int128.min, 1])), encoding: .utf8), "[\(Int128.min),1]")
        expectNoDifference(String(data: try encoder.encode(FiniteFloatEncoder(UInt128.max)), encoding: .utf8), "\(UInt128.max)")
    }

    @Test func loadsUnalignedBytesWithBoundsChecking() {
        let bytes: [UInt8] = [0x01, 0x02, 0x00, 0x00, 0x00]
        let span = bytes.span.bytes
        expectNoDifference(span.loadUnaligned(fromByteOffset: 1, as: UInt32.self), 0x0000_0002)
        expectNoDifference(span.loadUnaligned(fromByteOffset: nil, as: UInt32.self), nil)
        expectNoDifference(span.loadUnaligned(fromByteOffset: -1, as: UInt32.self), nil)
        expectNoDifference(span.loadUnaligned(fromByteOffset: 2, as: UInt32.self), nil)
    }
}
