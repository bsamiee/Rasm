internal import AsyncAlgorithms
internal import CustomDump
internal import Encoding
internal import Errors
internal import Foundation
internal import MacroSupport
internal import PropertyBased
internal import SwiftDiagnostics
internal import SwiftSyntax
internal import SwiftSyntaxBuilder
internal import Testing

// --- [TYPES] ---------------------------------------------------------------------------

fileprivate typealias MaybeInt = Int?
private typealias IntArrayAlias = [Int]
private typealias IntAlias = Int
private typealias StringDict = [String: String]

private enum NonCodableTag {}

// --- [MODELS] --------------------------------------------------------------------------

private struct Numbered: Codable, Equatable, Sendable {
    let number: Int
}

private struct OptionalFieldsKnown: Codable, Equatable, Sendable {
    let a: Int
    let b: Int?
}

private struct FirstNameKnown: Codable, Equatable, Sendable {
    let firstName: String
    let middleName: String?
}

private struct SnakeCaseKnown: Codable, Equatable, Sendable {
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

    private enum CodingKeys: String, CodingKey {
        case a, extra
    }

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

@TaggedEncodable
@TaggedDecodable
private enum CaseDependentKnown: Equatable, Sendable {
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

private enum Role: String, Sendable {
    case button = "AXButton"
}

@TaggedEncodable
@TaggedDecodable
private enum Event: Equatable {
    case opened(Numbered)
    case moved(window: Int, title: String?, extra: Optional<Int>)
    case prompting(default: Int?, cancel: Int?)
    case colliding(encoder: String, fields: [Int], tag: Bool)
    case closed
    case `default`
}

@TaggedEncodable
@TaggedDecodable
fileprivate enum AliasEvent: Equatable {
    case item(required: Int, optional: MaybeInt)
}

@TaggedEncodable
@TaggedDecodable
private enum ConditionalEvent: Equatable {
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

@TaggedEncodable
private enum InactiveConditionalEvent {
    #if false
        case dormant(Int)
    #endif
}

@TaggedEncodable
private enum EmptyTaggedEvent {}

public enum PublicExtensionTaggedHost: Sendable {}

public extension PublicExtensionTaggedHost {
    #if true
        @TaggedEncodable
        @TaggedDecodable
        enum Nested: Equatable, Sendable {
            case ping(id: Int)
        }
    #endif
}

package enum PackageExtensionTaggedHost {}

package extension PackageExtensionTaggedHost {
    @TaggedEncodable
    @TaggedDecodable
    enum Nested: Equatable {
        case pong(name: String)
    }
}

@TaggedEncodable
@TaggedDecodable
private enum GenericEvent<Value: Equatable, Phantom>: Equatable {
    case entry(value: Value)
}

private struct TaggedCollisionPayload: Encodable, Equatable {
    private enum CodingKeys: String, CodingKey {
        case tag = "_tag"
    }

    let tag: String
}

private struct AllowedNestedChildTagPayload: Codable, Equatable {
    let child: Event
}

private struct NestedKeyedTagPayload: Encodable {
    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: TaggedCodingKey.self)
        var nested = container.nestedContainer(keyedBy: TaggedCodingKey.self, forKey: .tag)
        try nested.encode("spoof", forKey: TaggedCodingKey("child"))
    }
}

private struct UnusedNestedKeyedTagPayload: Encodable {
    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: TaggedCodingKey.self)
        _ = container.nestedContainer(keyedBy: TaggedCodingKey.self, forKey: .tag)
    }
}

private struct NestedUnkeyedTagPayload: Encodable {
    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: TaggedCodingKey.self)
        var nested = container.nestedUnkeyedContainer(forKey: .tag)
        try nested.encode("spoof")
    }
}

private struct SuperTagPayload: Encodable {
    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: TaggedCodingKey.self)
        try "spoof".encode(to: container.superEncoder(forKey: .tag))
    }
}

private struct EmptyContainerlessPayload: Encodable {
    func encode(to _: any Encoder) throws {}
}

@TaggedEncodable
private enum CollisionEvent {
    case payload(TaggedCollisionPayload)
    case nestedKeyed(NestedKeyedTagPayload)
    case unusedNestedKeyed(UnusedNestedKeyedTagPayload)
    case nestedUnkeyed(NestedUnkeyedTagPayload)
    case superTag(SuperTagPayload)
    case containerless(EmptyContainerlessPayload)
    case childObject(AllowedNestedChildTagPayload)
    case arrayAlias(IntArrayAlias)
    case scalarAlias(IntAlias)
}

@TaggedEncodable
@TaggedDecodable
private enum StringDictEvent: Equatable {
    case map(StringDict)
    case array(IntArrayAlias)
}

@MainActor
@TaggedEncodable
@TaggedDecodable
private enum IsolatedTagged: Equatable {
    case ping(code: Int)
}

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
    @ErrorReason
    enum Reason: Sendable {
        case failed(Int)
        case unmatched(SearchError)
    }

    let subject: String
    let reason: Reason
    let recoverySuggestion: String?

    init(subject: String, reason: Reason, recoverySuggestion: String? = nil) {
        self.subject = subject
        self.reason = reason
        self.recoverySuggestion = recoverySuggestion
    }
}

private struct ChainedError: CustomNSError, LocalizedError {
    let label: String
    let underlying: (any Error)?

    var errorDescription: String? { label }

    var errorUserInfo: [String: Any] { underlying.map { error in [NSUnderlyingErrorKey: error] } ?? [:] }
}

private struct MultiCauseError: CustomNSError, Sendable {
    let causes: [any Error & Sendable]

    var errorUserInfo: [String: Any] { [NSMultipleUnderlyingErrorsKey: causes] }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

private func nested(_ depth: Int) -> Data { Data((String(repeating: "[", count: depth) + String(repeating: "]", count: depth)).utf8) }

@Suite
struct HexTests {
    @Test
    func roundTrip() async {
        await propertyCheck(input: Gen<UInt8>.value().array(of: 0...64), Gen.bool) { bytes, uppercase in
            let letterCase: Hex.Case = uppercase ? .upper : .lower
            expectNoDifference(Hex.decode(Hex.encode(bytes, letterCase: letterCase)), bytes)
        }
    }

    @Test(arguments: [("", ""), ("f", "66"), ("fo", "666F"), ("foo", "666F6F"), ("foob", "666F6F62"), ("fooba", "666F6F6261"), ("foobar", "666F6F626172")] as [(String, String)])
    func matchesTheBase16Vectors(text: String, hex: String) {
        expectNoDifference(Hex.encode(Array(text.utf8), letterCase: .upper), hex)
        let bytes = sequence(state: text.utf8.makeIterator()) { iterator in iterator.next() }
        expectNoDifference(Hex.encode(bytes), hex.lowercased())
        expectNoDifference(Hex.decode(hex.lowercased()), Array(text.utf8))
    }

    @Test(arguments: ["0", "0g", "\u{FF21}\u{FF22}"])
    func refusesNonHexText(text: String) {
        expectNoDifference(Hex.decode(text), nil)
    }
}

@Suite
struct JSONValueTests {
    @Test
    func decodesEveryKind() throws {
        let text = Data(#"{"a":null,"b":[true,1.5,"x",[2],{"c":[]}],"d":{"e":"f"}}"#.utf8)
        expectNoDifference(
            try JSONDecoder().decode(JSONValue.self, from: text),
            .object(["a": .null, "b": .array([.bool(true), .number(1.5), .string("x"), .array([.integer(2)]), .object(["c": .array([])])]), "d": .object(["e": .string("f")])]),
        )
    }

    @Test
    func encodesEveryKind() throws {
        let value: JSONValue = .array([.null, .bool(false), .number(-3), .string("é"), .array([.array([])]), .object(["k": .array([.null])])])
        expectNoDifference(String(data: try JSONEncoder().encode(value), encoding: .utf8), #"[null,false,-3,"é",[[]],{"k":[null]}]"#)
    }

    @Test
    func preservesFullInt64AndUInt64Precision() throws {
        let precise: Int64 = 9_007_199_254_740_993
        let json = Data("[\(Int64.min),\(precise),\(Int64.max),\(UInt64.max)]".utf8)
        let decoded = try JSONDecoder().decode(JSONValue.self, from: json)
        expectNoDifference(
            decoded,
            .array([.integer(Int64.min), .integer(precise), .integer(Int64.max), .unsignedInteger(UInt64.max)]),
        )
        let reencoded = String(data: try JSONEncoder().encode(decoded), encoding: .utf8)
        expectNoDifference(reencoded, "[\(Int64.min),\(precise),\(Int64.max),\(UInt64.max)]")
    }

    @Test
    func refusesNestingDeeperThanOneHundredTwentyEightLevels() throws {
        _ = try JSONDecoder().decode(JSONValue.self, from: nested(128))
        switch #expect(throws: DecodingError.self, performing: { try JSONDecoder().decode(JSONValue.self, from: nested(129)) }) {
            case .dataCorrupted, nil: break
            case let error?: Issue.record("nesting of 129 levels refused as \(error) in place of dataCorrupted")
        }
    }

    @Test
    func decodesOnlyATopLevelMatchingTypeWithoutSwallowingNestedTypeMismatch() throws {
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

    @Test
    func keepsUnknownSpellings() throws {
        let read = try JSONDecoder().decode([Lenient<Role>].self, from: Data(#"["AXButton","AXSplitter"]"#.utf8))
        expectNoDifference(read.map(\.rawValue), ["AXButton", "AXSplitter"])
        expectNoDifference(read.map { role in role == .known(.button) }, [true, false])
    }

    @Test
    func keepsFieldsBesideKnownKeysDropsClearedOptionalsPreservesUnrelatedSnakeCaseAndMatchesConstructedOwnership() throws {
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

        let constructedCleared = JSONDocument(
            fields: ["a": .integer(1), "b": .integer(2), "extra": .integer(3)],
            known: OptionalFieldsKnown(a: 1, b: nil),
        )
        expectNoDifference(String(decoding: try encoder.encode(constructedCleared), as: UTF8.self), #"{"a":1,"extra":3}"#)

        let independentSnake = JSONDocument(
            fields: ["firstName": .string("Ada"), "first_name": .string("independent"), "middleName": .string("Byron")],
            known: FirstNameKnown(firstName: "Grace", middleName: nil),
        )
        expectNoDifference(
            String(decoding: try encoder.encode(independentSnake), as: UTF8.self),
            #"{"firstName":"Grace","first_name":"independent"}"#,
        )

        let decodedIndependentSnake = try JSONDecoder().decode(
            JSONDocument<FirstNameKnown>.self,
            from: Data(#"{"firstName":"Ada","first_name":"independent","middleName":"Byron"}"#.utf8),
        )
        expectNoDifference(
            String(decoding: try encoder.encode(decodedIndependentSnake.replacingKnown(FirstNameKnown(firstName: "Grace", middleName: nil))), as: UTF8.self),
            #"{"firstName":"Grace","first_name":"independent"}"#,
        )

        let explicitSnake = try JSONDecoder().decode(
            JSONDocument<ExplicitSnakeKnown>.self,
            from: Data(#"{"first_name":"Ada","middle_name":"Byron","extra_note":"kept"}"#.utf8),
        )
        expectNoDifference(
            String(decoding: try encoder.encode(explicitSnake.replacingKnown(ExplicitSnakeKnown(firstName: "Grace", middleName: nil))), as: UTF8.self),
            #"{"extra_note":"kept","first_name":"Grace"}"#,
        )

        let snakeDecoder = JSONDecoder()
        snakeDecoder.keyDecodingStrategy = .convertFromSnakeCase
        let snakeEncoder = JSONEncoder()
        snakeEncoder.outputFormatting = .sortedKeys
        snakeEncoder.keyEncodingStrategy = .convertToSnakeCase
        let snakeDoc = try snakeDecoder.decode(
            JSONDocument<SnakeCaseKnown>.self,
            from: Data(#"{"first_name":"Ada","middle_name":"Byron","extra_note":"kept"}"#.utf8),
        )
        expectNoDifference(
            String(decoding: try snakeEncoder.encode(snakeDoc.replacingKnown(SnakeCaseKnown(firstName: "Grace", middleName: nil))), as: UTF8.self),
            #"{"extra_note":"kept","first_name":"Grace"}"#,
        )
        var mutatedSnake = snakeDoc
        mutatedSnake.known = SnakeCaseKnown(firstName: "Grace", middleName: nil)
        expectNoDifference(
            String(decoding: try snakeEncoder.encode(mutatedSnake), as: UTF8.self),
            #"{"extra_note":"kept","first_name":"Grace"}"#,
        )

        let wideJSON = Data(#"{"signed":170141183460469231731687303715884105727,"unsigned":340282366920938463463374607431768211455,"optionalSigned":-9,"extra":"ok"}"#.utf8)
        let wideDoc = try JSONDecoder().decode(JSONDocument<WideOptionalKnown>.self, from: wideJSON)
        expectNoDifference(
            wideDoc.known,
            WideOptionalKnown(signed: Int128.max, unsigned: UInt128.max, optionalSigned: -9, optionalUnsigned: nil),
        )

        let decodedContains = try JSONDecoder().decode(JSONDocument<ContainsCheckKnown>.self, from: Data(#"{"a":1,"extra":99}"#.utf8))
        let constructedContains = JSONDocument(fields: ["a": .integer(1), "extra": .integer(99)], known: ContainsCheckKnown(a: 1, extra: nil))
        expectNoDifference(String(decoding: try encoder.encode(decodedContains), as: UTF8.self), #"{"a":1,"extra":99}"#)
        expectNoDifference(String(decoding: try encoder.encode(constructedContains), as: UTF8.self), #"{"a":1,"extra":99}"#)

        let caseDoc = try JSONDecoder().decode(JSONDocument<CaseDependentKnown>.self, from: Data(#"{"_tag":"alpha","x":1,"extra":9}"#.utf8))
        let switchedCase = caseDoc.replacingKnown(.beta(y: 2))
        expectNoDifference(String(decoding: try encoder.encode(switchedCase), as: UTF8.self), #"{"_tag":"beta","extra":9,"x":1,"y":2}"#)

        let wrongTypedFirstOptional = JSONDocument(
            fields: ["b": .string("wrong"), "c": .integer(9), "extra": .integer(1)],
            known: TwoOptionalsKnown(b: nil, c: nil),
        )
        expectNoDifference(
            String(decoding: try encoder.encode(wrongTypedFirstOptional), as: UTF8.self),
            #"{"extra":1}"#,
        )
    }
}

@Suite
struct CaseEncodingTests {
    @Test
    func tagsEachValueWithItsCaseBesideItsFieldsOmitsAbsentOnesAndEscapesKeywords() async throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let events: [Event] = [
            .opened(Numbered(number: 3)),
            .moved(window: 7, title: "Untitled", extra: 9),
            .moved(window: 7, title: nil, extra: nil),
            .prompting(default: 5, cancel: nil),
            .colliding(encoder: "a", fields: [1, 2], tag: true),
            .closed,
            .default,
        ]
        let encoded = try encoder.encode(events)
        expectNoDifference(
            String(data: encoded, encoding: .utf8),
            #"[{"_tag":"opened","number":3},{"_tag":"moved","extra":9,"title":"Untitled","window":7},{"_tag":"moved","window":7},{"_tag":"prompting","default":5},{"_tag":"colliding","encoder":"a","fields":[1,2],"tag":true},{"_tag":"closed"},{"_tag":"default"}]"#,
        )
        let decoded = try JSONDecoder().decode([Event].self, from: encoded)
        expectNoDifference(decoded, events)

        let aliasEvents: [AliasEvent] = [.item(required: 1, optional: 5), .item(required: 2, optional: nil)]
        let aliasEncoded = try encoder.encode(aliasEvents)
        expectNoDifference(
            String(data: aliasEncoded, encoding: .utf8),
            #"[{"_tag":"item","optional":5,"required":1},{"_tag":"item","required":2}]"#,
        )
        expectNoDifference(try JSONDecoder().decode([AliasEvent].self, from: aliasEncoded), aliasEvents)

        let conditional: [ConditionalEvent] = [.common(id: 1), .macEvent(id: 2, label: "hi"), .overloaded(value: 3), .activeBranch(Numbered(number: 9)), .siblingKeyEvent(id: 12)]
        let conditionalEncoded = try encoder.encode(conditional)
        expectNoDifference(
            String(data: conditionalEncoded, encoding: .utf8),
            #"[{"_tag":"common","id":1},{"_tag":"macEvent","id":2,"label":"hi"},{"_tag":"overloaded","value":3},{"_tag":"activeBranch","number":9},{"_tag":"siblingKeyEvent","id":12}]"#,
        )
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
        #expect(throws: EncodingError.self) { try encoder.encode(CollisionEvent.arrayAlias([])) }
        #expect(throws: EncodingError.self) { try encoder.encode(CollisionEvent.arrayAlias([1, 2])) }
        #expect(throws: EncodingError.self) { try encoder.encode(CollisionEvent.scalarAlias(42)) }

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
        await MainActor.run {
            expectNoDifference(decodedIsolated, isolated)
        }

        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode(Event.self, from: Data(#"{"_tag":"unknown"}"#.utf8))
        }
    }

    @Test
    func rejectsOverloadedCasesAcrossActiveSiblingConditionalBlocks() throws {
        let siblingConflictDecl = try #require(
            DeclSyntax(
                """
                enum Conflict {
                    #if true
                        case item(Int)
                    #endif
                    #if os(macOS)
                        case item(String)
                    #endif
                }
                """
            )
            .as(EnumDeclSyntax.self)
        )
        let siblingResult = collectEnumMembers(in: siblingConflictDecl.memberBlock.members, macro: "@TaggedEncodable") { element in
            (element.name.trimmedDescription, [])
        }
        expectNoDifference(siblingResult.diagnostics.count, 1)
        #expect(siblingResult.diagnostics[0].message.contains("Duplicate or overloaded case 'item'"))

        let mutuallyExclusiveDecl = try #require(
            DeclSyntax(
                """
                enum Exclusive {
                    #if os(macOS)
                        case item(Int)
                    #else
                        case item(String)
                    #endif
                }
                """
            )
            .as(EnumDeclSyntax.self)
        )
        let exclusiveResult = collectEnumMembers(in: mutuallyExclusiveDecl.memberBlock.members, macro: "@TaggedEncodable") { element in
            (element.name.trimmedDescription, [])
        }
        expectNoDifference(exclusiveResult.diagnostics.isEmpty, true)
    }

    @Test
    func encodesResultsAsBareSuccessUsingEncoderStrategiesOrDollarError() throws {
        let encoder = JSONLines.encoder(keyOrder: .sorted)
        let ok = try encoder.encode(EncodedResult(Result<Numbered, SampleError>.success(Numbered(number: 4))))
        expectNoDifference(String(data: ok, encoding: .utf8), #"{"number":4}"#)

        let dateOk = try encoder.encode(EncodedResult(Result<Date, SampleError>.success(Date(timeIntervalSince1970: 0.25))))
        expectNoDifference(String(data: dateOk, encoding: .utf8), #""1970-01-01T00:00:00.250Z""#)

        let failed = try encoder.encode(EncodedResult(Result<Numbered, SampleError>.failure(SampleError(subject: "item", reason: .failed(2), recoverySuggestion: "retry"))))
        expectNoDifference(
            String(data: failed, encoding: .utf8),
            #"{"$error":{"_tag":"SampleError","message":"item failed 2","reason":"failed","recoverySuggestion":"retry","subject":"item","values":["2"]}}"#,
        )
    }

    @Test
    func capsEncodedErrorCausesAtDepthTwoAndHoistsShallowestSearchErrorEvenAfterWideDepthOne() throws {
        let deep = ChainedError(label: "d0", underlying: ChainedError(label: "d1", underlying: ChainedError(label: "d2", underlying: ChainedError(label: "d3", underlying: nil))))
        let decoded = try JSONDecoder().decode(
            JSONValue.self,
            from: JSONLines.encoder(keyOrder: .sorted).encode(EncodedError(error: deep)),
        )
        let expected: JSONValue = .object([
            "name": .string(String(reflecting: ChainedError.self)),
            "message": .string("d0"),
            "cause": .object([
                "name": .string(String(reflecting: ChainedError.self)),
                "message": .string("d1"),
                "cause": .object([
                    "name": .string(String(reflecting: ChainedError.self)),
                    "message": .string("d2"),
                ]),
            ]),
        ])
        expectNoDifference(decoded, expected)

        let shallowMiss = SearchError(subject: "window", reason: .missing, query: "OK", candidates: [])
        let deepMiss = SearchError(subject: "button", reason: .missing, query: "NO", candidates: [])
        let competing = MultiCauseError(causes: [ChainedError(label: "d1", underlying: deepMiss), shallowMiss])
        let hoisted = try JSONDecoder().decode(
            JSONValue.self,
            from: JSONLines.encoder(keyOrder: .sorted).encode(EncodedError(error: competing)),
        )
        expectNoDifference(
            hoisted,
            .object([
                "_tag": .string("SearchError"),
                "reason": .object(["_tag": .string("Missing")]),
                "subject": .string("window"),
                "query": .string("OK"),
                "candidates": .array([]),
                "message": .string((competing as NSError).localizedDescription),
            ]),
        )

        let wideDepth1: [any Error & Sendable] = (0..<65).map { index in
            index == 64
                ? ChainedError(label: "d64", underlying: deepMiss)
                : ChainedError(label: "d\(index)", underlying: nil)
        }
        let wideRoot = MultiCauseError(causes: wideDepth1)
        let wideHoisted = try JSONDecoder().decode(
            JSONValue.self,
            from: JSONLines.encoder(keyOrder: .sorted).encode(EncodedError(error: wideRoot, search: .hoist)),
        )
        expectNoDifference(
            wideHoisted,
            .object([
                "_tag": .string("SearchError"),
                "reason": .object(["_tag": .string("Missing")]),
                "subject": .string("button"),
                "query": .string("NO"),
                "candidates": .array([]),
                "message": .string((wideRoot as NSError).localizedDescription),
            ]),
        )
    }

    @Test
    func nestsSearchLeavesWithoutChangingTheStatedErrorOrItsDepthLimit() throws {
        let miss = SearchError(subject: "button", reason: .ambiguous, candidates: ["A", "B"])
        let error = SampleError(subject: "selection", reason: .unmatched(miss), recoverySuggestion: "choose")
        let encoder = JSONLines.encoder(keyOrder: .sorted)
        let nested = try encoder.encode(EncodedError(error: error, search: .nest))
        expectNoDifference(
            String(decoding: nested, as: UTF8.self),
            #"{"_tag":"SampleError","cause":{"_tag":"SearchError","candidates":["A","B"],"message":"Multiple button, candidates: A and B","reason":{"_tag":"Ambiguous"},"subject":"button"},"message":"selection unmatched Multiple button, candidates: A and B","reason":"unmatched","recoverySuggestion":"choose","subject":"selection","values":["Multiple button, candidates: A and B"]}"#,
        )
        let wrapped = ChainedError(label: "outer", underlying: error)
        let depthTwo = try JSONDecoder().decode(JSONValue.self, from: encoder.encode(EncodedError(error: wrapped, search: .nest)))
        expectNoDifference(
            depthTwo,
            .object([
                "name": .string(String(reflecting: ChainedError.self)),
                "message": .string("outer"),
                "cause": try JSONDecoder().decode(JSONValue.self, from: nested),
            ]),
        )
    }
}

@Suite
struct JSONLinesTests {
    @Test(
        arguments: [
            (["{}\n\n[1]\n\"tail\""], ["{}", "", "[1]", "\"tail\""]),
            (["{}\n"], ["{}"]),
            ([""], []),
            (["{\"a\":", "1}\n{\"b\"", ":2}\n\"end\""], ["{\"a\":1}", "{\"b\":2}", "\"end\""]),
        ] as [([String], [String?])]
    )
    func splitsAtNewlinesAcrossChunkBoundaries(chunks: [String], expected: [String?]) async throws {
        let lines = try await JSONLines.chunks(chunks.map { text in Data(text.utf8) }.async).reduce(into: [String?]()) { collected, line in
            collected.append(String(data: line, encoding: .utf8))
        }
        expectNoDifference(lines, expected)
    }

    @Test
    func refusesLinesExceedingMaxBytes() async throws {
        await #expect(throws: LineOverflowError(limit: 4)) {
            for try await _ in JSONLines.chunks([Data("12345\n".utf8)].async, maxBytes: 4) {}
        }
    }

    @Test
    func writesOneSortedLineWithFractionalSecondDatesAndRefusesPrettyPrintedAndInvalidUTF8() throws {
        let line = try JSONLines.encode(Stamp(path: "a/b", at: Date(timeIntervalSince1970: 0.25)), using: JSONLines.encoder(keyOrder: .sorted))
        expectNoDifference(String(data: line, encoding: .utf8), "{\"at\":\"1970-01-01T00:00:00.250Z\",\"path\":\"a/b\"}\n")
        expectNoDifference(try JSONLines.decode(Numbered.self, from: Data("{\"number\":7}\n".utf8)), Numbered(number: 7))

        let prettyEncoder = JSONLines.encoder()
        prettyEncoder.outputFormatting = [.prettyPrinted]
        #expect(throws: EncodingError.self) {
            try JSONLines.encode(Numbered(number: 1), using: prettyEncoder)
        }

        let malformedUnreadUTF8 = Data(Array("{\"number\":1,\"unread\":\"".utf8) + [0xFF, 0xFE] + Array("\"}\n".utf8))
        #expect(throws: DecodingError.self) {
            try JSONLines.decode(Numbered.self, from: malformedUnreadUTF8)
        }
    }

    @Test
    func coercesNonFiniteFloatsAndDoublesToZeroAndForwardsWideIntegers() throws {
        let encoder = JSONLines.encoder(keyOrder: .sorted)
        let line = try JSONLines.encode(
            NonFiniteSample(double: .infinity, float: .nan, nested: [-.infinity, 1.5], at: Date(timeIntervalSince1970: 0)),
            using: encoder,
        )
        expectNoDifference(String(data: line, encoding: .utf8), "{\"at\":\"1970-01-01T00:00:00.000Z\",\"double\":0,\"float\":0,\"nested\":[0,1.5]}\n")
        expectNoDifference(String(data: try encoder.encode(FiniteFloatEncoder(Double.nan)), encoding: .utf8), "0")
        expectNoDifference(String(data: try encoder.encode(FiniteFloatEncoder([Float.infinity, 2.5])), encoding: .utf8), "[0,2.5]")

        let wide = WideIntSample(signed: Int128.max, unsigned: UInt128.max)
        expectNoDifference(
            String(data: try encoder.encode(FiniteFloatEncoder(wide)), encoding: .utf8),
            #"{"signed":170141183460469231731687303715884105727,"unsigned":340282366920938463463374607431768211455}"#,
        )
        expectNoDifference(
            String(data: try encoder.encode(FiniteFloatEncoder([Int128.min, 1])), encoding: .utf8),
            "[\(Int128.min),1]",
        )
        expectNoDifference(
            String(data: try encoder.encode(FiniteFloatEncoder(UInt128.max)), encoding: .utf8),
            "\(UInt128.max)",
        )
    }

    @Test
    func loadsUnalignedBytesWithBoundsChecking() {
        let bytes: [UInt8] = [0x01, 0x02, 0x00, 0x00, 0x00]
        let span = bytes.span.bytes
        expectNoDifference(span.loadUnaligned(fromByteOffset: 1, as: UInt32.self), 0x0000_0002)
        expectNoDifference(span.loadUnaligned(fromByteOffset: nil, as: UInt32.self), nil)
        expectNoDifference(span.loadUnaligned(fromByteOffset: -1, as: UInt32.self), nil)
        expectNoDifference(span.loadUnaligned(fromByteOffset: 2, as: UInt32.self), nil)
    }
}
