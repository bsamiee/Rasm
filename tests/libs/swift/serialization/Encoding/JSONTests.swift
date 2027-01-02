internal import CasePathsCore
internal import CustomDump
internal import Encoding
internal import Foundation
internal import PropertyBased
internal import Testing

// --- [FIXTURES] ------------------------------------------------------------------------

private let objects: Generator<[String: JSONValue], some SendableSequenceType> = {
    let scalar = Gen.frequency(
        (1, Gen.always(JSONValue.null)), (2, Gen.bool.map(JSONValue.bool)), (4, Gen<Int64>.value().map { JSONValue.integer(Int128($0)) }),
        (4, Gen.lowercaseLetter.string(of: 0...6).map(JSONValue.string)))
    let name = Gen.oneOf(Gen.element(of: ["login", "overflow", "accessToken", "expiresAt"]).map { name in "other_\(name ?? "")" }, Gen.lowercaseLetter.string(of: 1...4).map { name in "x\(name)" })
    let nested = zip(name, scalar.array(of: 0...3)).map { name, values in JSONValue.object([name: .array(values)]) }
    return zip(name, Gen.oneOf(scalar, nested)).array(of: 0...5).map { fields in Dictionary(fields) { first, _ in first } }
}()

// --- [MODELS]

private struct Row: Codable, Identifiable {
    let id: Int
    var name: String
}

@DefaultedCodable private struct Rows { @KeepingUnknown var rows: [Row] = [] }

private struct Token: Codable, Equatable {
    var accessToken: String
    var expiresAt: Double?
}

private struct Item: Codable, Equatable {
    var login: JSONDocument<Token>?
    var overflow: JSONValue?
}

@TaggedCodable private enum Login: Equatable {
    case key(value: String)
    case account(id: Int)
}

private struct EnvelopeDocument: Codable, Equatable {
    var inner: JSONDocument<Token>
    var login: Login
    var dropped: Int?
}

private enum Side: String, Codable { case left, right }

private enum Moded: Codable, Equatable {
    enum CodingKeys: CodingKey { case mode, extra }

    case plain(String)
    case nested(size: Int)

    init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        let mode = try fields.decode(String.self, forKey: .mode)
        self = mode == "nested" ? .nested(size: try fields.nestedContainer(keyedBy: StringCodingKey.self, forKey: .extra).decode(Int.self, forKey: "size")) : .plain(mode)
    }

    func encode(to encoder: any Encoder) throws {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .plain(let mode): try fields.encode(mode, forKey: .mode)
        case .nested(let size):
            try fields.encode("nested", forKey: .mode)
            var extra = fields.nestedContainer(keyedBy: StringCodingKey.self, forKey: .extra)
            try extra.encode(size, forKey: "size")
        }
    }
}

private struct KeyedProbe: Codable, Equatable {
    enum CodingKeys: String, CodingKey { case flag, missing }

    let sawFlag: Bool
    let sawMissing: Bool

    init(sawFlag: Bool = false, sawMissing: Bool = false) { (self.sawFlag, self.sawMissing) = (sawFlag, sawMissing) }

    init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        _ = fields.allKeys
        sawFlag = fields.contains(.flag)
        sawMissing = fields.contains(.missing)
    }

    func encode(to encoder: any Encoder) throws { _ = encoder.container(keyedBy: CodingKeys.self) }
}

private struct Extensions: Codable, Equatable {
    var values: [String: Int]

    init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: StringCodingKey.self)
        values = try Dictionary(uniqueKeysWithValues: fields.allKeys.filter { key in key.stringValue.hasPrefix("x_") }.map { key in (key.stringValue, try fields.decode(Int.self, forKey: key)) })
    }

    func encode(to encoder: any Encoder) throws { try values.encode(to: encoder) }
}

private struct ConfiguredModel: Codable, Equatable {
    private enum CodingKeys: CodingKey { case fieldName }

    static let markerKey = CodingUserInfoKey(rawValue: "ConfiguredModel.marker")

    var fieldName: Double

    init(fieldName: Double) { self.fieldName = fieldName }

    init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        let seen = Self.markerKey.flatMap { decoder.userInfo[$0] as? String }
        try DecodingError.require(seen == "decode-marker", .dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Missing decode marker")))
        fieldName = try fields.decode(Double.self, forKey: .fieldName)
    }

    func encode(to encoder: any Encoder) throws {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        let seen = Self.markerKey.flatMap { encoder.userInfo[$0] as? String }
        try EncodingError.require(seen == "encode-marker", .invalidValue(self, .init(codingPath: encoder.codingPath, debugDescription: "Missing encode marker")))
        try fields.encode(fieldName, forKey: .fieldName)
    }
}

private struct FailingModel: Encodable {
    let failure: any Error

    func encode(to _: any Encoder) throws { throw failure }
}

// --- [CODEC]

func json(_ value: some Encodable, using encoder: JSONEncoder = JSONEncoder(outputFormatting: [.sortedKeys, .withoutEscapingSlashes])) throws -> String {
    String(decoding: try encoder.encode(value), as: UTF8.self)
}

func decoded<Value: Decodable>(_ type: Value.Type, _ text: String, using decoder: JSONDecoder = JSONDecoder()) throws -> Value { try decoder.decode(type, from: Data(text.utf8)) }

// --- [TESTS] ---------------------------------------------------------------------------

struct JSONDocumentTests {
    @Test func editingAndReorderingRepeatedIDsKeepsEachOccurrencesUnknownFields() throws {
        var items = try decoded(Rows.self, #"{"rows":[{"id":1,"name":"old","x":1},{"id":2,"name":"b","z":3},{"id":1,"name":"c","x":2}]}"#)
        items.rows = [items.rows[1], Row(id: 1, name: "a"), items.rows[2], Row(id: 3, name: "d")]
        expectNoDifference(try json(items), #"{"rows":[{"id":2,"name":"b","z":3},{"id":1,"name":"a","x":1},{"id":1,"name":"c","x":2},{"id":3,"name":"d"}]}"#)
        expectNoDifference(try json(decoded(Rows.self, "{}")), #"{"rows":[]}"#)
    }

    @Test func anOptionalLossyFieldLeavesTheRestOfTheRecordIntact() throws {
        struct Event: Decodable {
            let startedAt: Date
            @Lossy var count: Int?
        }
        let data = #"{"started_at":"1970-01-01T00:00:00Z","count":"bad"}"#
        let event = try decoded(Event.self, data, using: JSONDecoder(dateDecodingStrategy: .iso8601, keyDecodingStrategy: .convertFromSnakeCase))
        expectNoDifference(event.startedAt, Date(timeIntervalSince1970: 0))
        expectNoDifference(event.count, nil)
        let samples = try decoded([Lossy<Int>].self, #"[1,null,"bad",2]"#)
        expectNoDifference(samples.map(\.wrappedValue), [1, nil, nil, 2])
        struct Cancelled: Decodable { init(from _: any Decoder) throws(any Error) { throw CancellationError() } }
        #expect(throws: CancellationError.self) { try decoded(Lossy<Cancelled>.self, "{}") }
    }

    @Test(arguments: ["1.00000000000000001", "-0.99999999999999999", "1.234567890123456789", "9007199254740993.25"]) func preservesAnUnknownDecimalWhenEditingItsNeighbor(gain: String) throws {
        var document = try decoded(JSONDocument<Item>.self, #"{"login":{"accessToken":"a","gain":\#(gain)}}"#)
        let value = try #require(document.known.login?.unknown["gain"])
        #expect(value.whole(as: Int128.self) == nil)
        document.known.login?.known.accessToken = "b"
        expectNoDifference(try json(document), #"{"login":{"accessToken":"b","gain":\#(gain)}}"#)
    }

    @Test func writesBackEveryFieldNoModelKnows() async {
        await propertyCheck(
            input: zip(objects, objects, objects),
            perform: { outer, inner, deepest in
                let token = inner.merging(["accessToken": .string("a"), "scopes": .object(deepest)]) { _, known in known }
                let file: JSONValue = .object(outer.merging(["login": .object(token), "overflow": .object(deepest)]) { _, known in known })
                let text = try json(file)
                var changed = try decoded(JSONDocument<Item>.self, text)
                expectNoDifference(try json(changed), text)
                changed.known.login?.known.accessToken = "b"
                changed.known.overflow = nil
                let expected = outer.merging(["login": .object(token.merging(["accessToken": .string("b")]) { _, new in new })]) { _, known in known }
                expectNoDifference(try json(changed), try json(JSONValue.object(expected)))
            }, sourceLocation: #Testing::sourceLocation)
    }

    @Test func dropsAClearedFieldAndKeepsItsNeighbors() throws {
        var document = try decoded(JSONDocument<Token>.self, #"{"accessToken":"a","expiresAt":1.5,"access_token":"other"}"#)
        expectNoDifference(document.unknown, ["access_token": .string("other")])
        document.known.expiresAt = nil
        expectNoDifference(try json(document), #"{"accessToken":"a","access_token":"other"}"#)
        expectNoDifference(try json(JSONDocument(Token(accessToken: "b", expiresAt: 2), keeping: document)), #"{"accessToken":"b","access_token":"other","expiresAt":2}"#)
        expectNoDifference(try json(JSONDocument(Token(accessToken: "a"))), #"{"accessToken":"a"}"#)
    }

    @Test func keepsAFieldItsModelListsAndNeverDecodes() throws {
        let document = try decoded(JSONDocument<Extensions>.self, #"{"theme":"dark","x_a":1}"#)
        expectNoDifference(document.unknown, ["theme": .string("dark")])
        expectNoDifference(try json(document), #"{"theme":"dark","x_a":1}"#)
    }

    @Test func checkingMembershipClaimsAKeyWithoutDecodingIt() throws {
        let document = try decoded(JSONDocument<KeyedProbe>.self, #"{"flag":null,"other":7}"#)
        #expect(document.known.sawFlag)
        #expect(!document.known.sawMissing)
        expectNoDifference(document.unknown, ["other": .integer(7)])
        expectNoDifference(try json(document), #"{"other":7}"#)
    }

    @Test func keepingCopiesOuterExtrasWhileRetainingIncomingNestedExtras() throws {
        let previous = try decoded(JSONDocument<EnvelopeDocument>.self, #"{"dropped":9,"inner":{"accessToken":"old","oldInner":1},"login":{"_tag":"key","value":"secret"},"oldOuter":"kept"}"#)
        let incomingInner = try decoded(JSONDocument<Token>.self, #"{"accessToken":"new","newInner":2}"#)
        let updated = JSONDocument(EnvelopeDocument(inner: incomingInner, login: .account(id: 5), dropped: nil), keeping: previous)
        expectNoDifference(try json(updated), #"{"inner":{"accessToken":"new","newInner":2},"login":{"_tag":"account","id":5},"oldOuter":"kept"}"#)
    }

    @Test(arguments: [#"{"accessToken":"a","refresh_token":1}"#, #"{"access_token":"a","accessToken":"b"}"#, #"{"access_token":"a"}"#]) func refusesAStrategyThatRenamesAField(text: String) throws {
        let decoder = JSONDecoder(keyDecodingStrategy: .convertFromSnakeCase)
        #expect(throws: DecodingError.self) { try decoded(JSONDocument<Token>.self, text, using: decoder) }
        expectNoDifference(try decoded(JSONDocument<Token>.self, #"{"accessToken":"a","theme":"dark"}"#, using: decoder).unknown, ["theme": .string("dark")])
    }

    @Test func writesAModelThatIsNoObjectUnderAPositionOfItsOwn() throws {
        expectNoDifference(try json(JSONDocument([1])), #"{"_0":[1]}"#)
        var document = try decoded(JSONDocument<Side>.self, #"{"_0":"left","x":2}"#)
        document.known = .right
        expectNoDifference(try json(document), #"{"_0":"right","x":2}"#)
    }

    @Test func writesTheFieldOfItsModelOverTheOneItKept() throws {
        var document = try decoded(JSONDocument<Moded>.self, #"{"mode":"plain","extra":7,"theme":"dark"}"#)
        document.known = .nested(size: 3)
        expectNoDifference(try json(document), #"{"extra":{"size":3},"mode":"nested","theme":"dark"}"#)
    }

    @Test func dropsTheFieldsOfTheCaseItReplaces() throws {
        var document = try decoded(JSONDocument<Login>.self, #"{"_tag":"key","value":"a","note":"kept"}"#)
        document.known = .account(id: 2)
        expectNoDifference(try json(document), #"{"_tag":"account","id":2,"note":"kept"}"#)
    }

    @Test func refusesAFileHoldingNoObject() { #expect(throws: DecodingError.self) { try decoded(JSONDocument<Token>.self, "[]") } }
}

struct JSONValueTests {
    @Test(
        arguments: [
            ("null", .null), ("true", .bool(true)), ("0", .integer(0)), ("1.5", .number(1.5)), (#""é""#, .string("é")), ("[[],{}]", .array([.array([]), .object([:])])),
            (#"{"empty_list":[null]}"#, .object(["empty_list": .array([.null])])), ("9007199254740993", .integer(9_007_199_254_740_993)), ("18446744073709551615", .integer(Int128(UInt64.max))),
            ("-170141183460469231731687303715884105728", .integer(.min)), ("170141183460469231731687303715884105728", .unsignedInteger(UInt128(Int128.max) + 1)),
            ("340282366920938463463374607431768211455", .unsignedInteger(.max))
        ] as [(String, JSONValue)]) func readsAndWritesEachKind(text: String, value: JSONValue) throws
    {
        let decoder = JSONDecoder(keyDecodingStrategy: .convertFromSnakeCase)
        expectNoDifference(try decoded(JSONValue.self, text, using: decoder), value)
        expectNoDifference(try json(value), text)
    }

    @Test(arguments: [Double.nan, Double.infinity, -Double.infinity]) func refusesNonfiniteFoundationNumbersAtTheirOriginalPath(value: Double) throws {
        let invalid = ["samples": [NSNumber(value: 3), NSNumber(value: value)]]
        let failure = try #require(throws: CodingError.self) { try JSONValue(foundation: invalid) }
        expectNoDifference(failure.formattedCodingPath, "samples/1")
        #expect(failure.errorDescription?.contains("samples/1") == true)
        switch failure {
        case .encoding(.invalidValue(_, let context)):
            #expect(context.codingPath.count == 2)
            #expect(context.codingPath.first?.stringValue == "samples")
            #expect(context.codingPath.last?.intValue == 1)
        default: Issue.record("Expected an invalid number at samples[1], found \(failure)")
        }
    }

    @Test func preservesFoundationBooleanIntegerAndRealKinds() throws {
        let numbers = [NSNumber(value: true), NSNumber(value: UInt64.max), NSNumber(value: 1.25)]
        expectNoDifference(try JSONValue(foundation: numbers), .array([.bool(true), .integer(Int128(UInt64.max)), .number(1.25)]))
    }

    @Test(arguments: [0, 5, -7, Int128(Int64.max), Int128(UInt64.max)]) func writesSignedIntegersIntoPropertyLists(value: Int128) throws {
        let fields = ["value": JSONValue.integer(value)]
        let written = try PropertyListEncoder().encode(fields)
        expectNoDifference(try PropertyListDecoder().decode([String: JSONValue].self, from: written), fields)
    }

    @Test func writesUnsignedIntegersIntoPropertyLists() throws {
        let unsigned = try PropertyListEncoder().encode([JSONValue.unsignedInteger(5)])
        expectNoDifference(try PropertyListDecoder().decode([UInt64].self, from: unsigned), [5])
    }

    @Test func convertsThroughConfiguredCodersOnceAndPreservesOriginalFailure() throws {
        let markerKey = try #require(ConfiguredModel.markerKey)
        let encoder = JSONEncoder(nonConformingFloatEncodingStrategy: .convertToString(positiveInfinity: "inf", negativeInfinity: "-inf", nan: "nan"))
        encoder.keyEncodingStrategy = .convertToSnakeCase
        encoder.userInfo[markerKey] = "encode-marker"
        let tree = try JSONValue(encoding: ConfiguredModel(fieldName: .infinity), using: encoder)
        expectNoDifference(tree, .object(["field_name": .string("inf")]))

        let decoder = JSONDecoder(keyDecodingStrategy: .convertFromSnakeCase)
        decoder.nonConformingFloatDecodingStrategy = .convertFromString(positiveInfinity: "inf", negativeInfinity: "-inf", nan: "nan")
        decoder.userInfo[markerKey] = "decode-marker"
        let invalid = #"{"field_name":"bad"}"#
        let original = try #require(throws: DecodingError.self) { try decoded(ConfiguredModel.self, invalid, using: decoder) }
        expectNoDifference(try tree.decoded(as: ConfiguredModel.self, using: decoder), ConfiguredModel(fieldName: .infinity))

        let badTree = try decoded(JSONValue.self, invalid)
        let failure = #expect(throws: CodingError.self) { try badTree.decoded(as: ConfiguredModel.self, using: decoder) }
        let expected = CodingError.decoding(original).reason
        expectNoDifference(failure?.reason, expected)
        expectNoDifference((failure?.originalError as? DecodingError).map { CodingError.decoding($0).reason }, expected)

        let sourceFailure = #expect(throws: CodingError.self) { try JSONValue(encoding: FailingModel(failure: CodingError.prettyPrinted)) }
        #expect(sourceFailure?.source != nil)
        #expect((sourceFailure?.originalError as? CodingError)?.prettyPrinted != nil)
        #expect((CodingError.prettyPrinted.originalError as? CodingError)?.prettyPrinted != nil)
    }

    @Test(arguments: [("[", "]"), (#"{"entry":"#, "}")]) func refusesTheLevelPastOneHundredTwentyEight(open: String, close: String) throws {
        func nested(_ levels: Int) -> String { String(repeating: open, count: levels) + "0" + String(repeating: close, count: levels) }
        let limit = 128
        _ = try decoded(JSONValue.self, nested(limit))
        let failure = #expect(throws: DecodingError.self) { try decoded(JSONValue.self, nested(limit + 1)) }
        switch failure {
        case .dataCorrupted(let context): expectNoDifference(context.codingPath.count, limit)
        default: Issue.record("Expected corrupted data, found \(String(describing: failure))")
        }
    }

    @Test func answersNothingForAnotherKindAloneAtTheTopOfAValue() throws {
        struct Matched: Decodable {
            let numbers: [Int]?

            init(from decoder: any Decoder) throws { numbers = try decoder.singleValueContainer().decodeIfMatching([Int].self) }
        }
        expectNoDifference(try decoded([Matched].self, #"[[1],"text",true,{},null]"#).map(\.numbers), [[1], nil, nil, nil, nil])
        #expect(throws: DecodingError.self) { try decoded([Matched].self, #"[["text"]]"#) }
    }
}

struct JSONLineTests {
    @Test func encodesLinesFractionalDatesAndConfiguredStrategies() throws {
        let line = try JSONEncoder(outputFormatting: .withoutEscapingSlashes).encodeLine(["a/b\n"])
        expectNoDifference(String(decoding: line, as: UTF8.self), "[\"a/b\\n\"]\n")
        expectNoDifference(try JSONDecoder().decode([String].self, from: line), ["a/b\n"])

        let dateEncoder = JSONEncoder(outputFormatting: .withoutEscapingSlashes, dateEncodingStrategy: .fractionalISO8601)
        expectNoDifference(try json([Date(timeIntervalSince1970: 0.25)], using: dateEncoder), #"["1970-01-01T00:00:00.250Z"]"#)

        let decoder = JSONDecoder(dateDecodingStrategy: .iso8601, keyDecodingStrategy: .convertFromSnakeCase)
        expectNoDifference(try decoded(Token.self, #"{"access_token":"a"}"#, using: decoder), Token(accessToken: "a"))
        let floatEncoder = JSONEncoder(nonConformingFloatEncodingStrategy: .convertToString(positiveInfinity: "inf", negativeInfinity: "-inf", nan: "nan"))
        expectNoDifference(try json([Double.infinity], using: floatEncoder), #"["inf"]"#)

        let failure = #expect(throws: CodingError.self) { try JSONEncoder(outputFormatting: .prettyPrinted).encodeLine([1]) }
        #expect(failure?.prettyPrinted != nil)
    }
}
