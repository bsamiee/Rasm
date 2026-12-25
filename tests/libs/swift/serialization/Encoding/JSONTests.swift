internal import AsyncAlgorithms
internal import CasePathsCore
internal import CustomDump
internal import Encoding
internal import Foundation
internal import PropertyBased
internal import Testing

// --- [FIXTURES] ------------------------------------------------------------------------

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

private enum Side: String, Codable { case left, right }

private struct Moded: Codable, Equatable {
    enum CodingKeys: CodingKey { case mode, extra }

    var mode: String
    var size: Int?

    init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        mode = try fields.decode(forKey: .mode)
        size = mode == "nested" ? try fields.nestedContainer(keyedBy: StringCodingKey.self, forKey: .extra).decode(Int.self, forKey: "size") : nil
    }

    func encode(to encoder: any Encoder) throws {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encode(mode, forKey: .mode)
        try size.map { size in
            var extra = fields.nestedContainer(keyedBy: StringCodingKey.self, forKey: .extra)
            try extra.encode(size, forKey: "size")
        }
    }
}

private struct Extensions: Codable, Equatable {
    var values: [String: Int]

    init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: StringCodingKey.self)
        values = try Dictionary(uniqueKeysWithValues: fields.allKeys.filter { key in key.stringValue.hasPrefix("x_") }.map { key in (key.stringValue, try fields.decode(Int.self, forKey: key)) })
    }

    func encode(to encoder: any Encoder) throws { try values.encode(to: encoder) }
}

private let objects: Generator<[String: JSONValue], some SendableSequenceType> = {
    let scalar = Gen.frequency(
        (1, Gen.always(JSONValue.null)), (2, Gen.bool.map { value in JSONValue.bool(value) }), (4, Gen<Int64>.value().map { value in JSONValue.integer(Int128(value)) }),
        (4, Gen.lowercaseLetter.string(of: 0...6).map { value in JSONValue.string(value) }))
    let name = Gen.oneOf(Gen.element(of: ["login", "overflow", "accessToken", "expiresAt"]).map { name in "other_\(name ?? "")" }, Gen.lowercaseLetter.string(of: 1...4).map { name in "x\(name)" })
    let nested = zip(name, scalar.array(of: 0...3)).map { name, values in JSONValue.object([name: .array(values)]) }
    return zip(name, Gen.oneOf(scalar, nested)).array(of: 0...5).map { fields in Dictionary(fields.map { ($0.0, $0.1) }) { first, _ in first } }
}()

private func json(_ value: some Encodable) throws -> String { String(decoding: try JSONEncoder(outputFormatting: [.sortedKeys, .withoutEscapingSlashes]).encode(value), as: UTF8.self) }

private func decoded<Value: Decodable>(_ type: Value.Type, _ text: String) throws -> Value { try JSONDecoder().decode(type, from: Data(text.utf8)) }

// --- [TESTS] ---------------------------------------------------------------------------

struct JSONDocumentTests {
    @Test func writesBackEveryFieldNoModelKnows() async {
        await propertyCheck(
            input: zip(objects, objects, objects),
            perform: { outer, inner, deepest in
                let token = inner.merging(["accessToken": .string("a"), "scopes": .object(deepest)]) { _, known in known }
                let file: JSONValue = .object(outer.merging(["login": .object(token), "overflow": .object(deepest)]) { _, known in known })
                let text = try json(file)
                expectNoDifference(try json(decoded(JSONDocument<Item>.self, text)), text)

                var changed = try decoded(JSONDocument<Item>.self, text)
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

    @Test(arguments: [#"{"accessToken":"a","refresh_token":1}"#, #"{"access_token":"a","accessToken":"b"}"#, #"{"access_token":"a"}"#]) func refusesAStrategyThatRenamesAField(text: String) throws {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        #expect(throws: DecodingError.self) { try decoder.decode(JSONDocument<Token>.self, from: Data(text.utf8)) }
        expectNoDifference(try decoder.decode(JSONDocument<Token>.self, from: Data(#"{"accessToken":"a","theme":"dark"}"#.utf8)).unknown, ["theme": .string("dark")])
    }

    @Test func writesAModelThatIsNoObjectUnderAPositionOfItsOwn() throws {
        expectNoDifference(try json(JSONDocument([1])), #"{"_0":[1]}"#)
        var document = try decoded(JSONDocument<Side>.self, #"{"_0":"left","x":2}"#)
        document.known = .right
        expectNoDifference(try json(document), #"{"_0":"right","x":2}"#)
    }

    @Test func writesTheFieldOfItsModelOverTheOneItKept() throws {
        var document = try decoded(JSONDocument<Moded>.self, #"{"mode":"plain","extra":7,"theme":"dark"}"#)
        document.known.mode = "nested"
        document.known.size = 3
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
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        expectNoDifference(try decoder.decode(JSONValue.self, from: Data(text.utf8)), value)
        expectNoDifference(try json(value), text)
    }

    @Test(arguments: [0, 5, -7, Int128(Int64.max), Int128(UInt64.max)]) func keepsAnIntegerOfAPropertyList(value: Int128) throws {
        let written = try PropertyListEncoder().encode(["value": JSONValue.integer(value)])
        expectNoDifference(try PropertyListDecoder().decode([String: JSONValue].self, from: written), ["value": .integer(value)])
    }

    @Test(arguments: [("[", "]"), (#"{"entry":"#, "}")]) func refusesTheLevelPastOneHundredTwentyEight(open: String, close: String) throws {
        func nested(_ levels: Int) -> String { String(repeating: open, count: levels) + "0" + String(repeating: close, count: levels) }
        _ = try decoded(JSONValue.self, nested(128))
        let failure = #expect(throws: DecodingError.self) { try decoded(JSONValue.self, nested(129)) }
        switch failure {
        case .dataCorrupted(let context): expectNoDifference(context.codingPath.count, 128)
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
    @Test func writesOneLine() throws {
        let line = try JSONEncoder(outputFormatting: .withoutEscapingSlashes).encodeLine(["a/b\n"])
        expectNoDifference(String(decoding: line, as: UTF8.self), "[\"a/b\\n\"]\n")
        expectNoDifference(try JSONDecoder().decode([String].self, from: line), ["a/b\n"])
    }

    @Test func writesFractionsOfASecond() throws {
        let encoder = JSONEncoder(outputFormatting: .withoutEscapingSlashes, dateEncodingStrategy: .fractionalISO8601)
        expectNoDifference(String(decoding: try encoder.encode([Date(timeIntervalSince1970: 0.25)]), as: UTF8.self), #"["1970-01-01T00:00:00.250Z"]"#)
    }

    @Test func takesEveryStrategyItIsGiven() throws {
        let decoder = JSONDecoder(dateDecodingStrategy: .iso8601, keyDecodingStrategy: .convertFromSnakeCase)
        expectNoDifference(try decoder.decode(Token.self, from: Data(#"{"access_token":"a"}"#.utf8)), Token(accessToken: "a"))
        let encoder = JSONEncoder(outputFormatting: [], nonConformingFloatEncodingStrategy: .convertToString(positiveInfinity: "inf", negativeInfinity: "-inf", nan: "nan"))
        expectNoDifference(String(decoding: try encoder.encode([Double.infinity]), as: UTF8.self), #"["inf"]"#)
    }

    @Test func refusesAnEncoderThatSplitsLines() {
        let failure = #expect(throws: CodingError.self) { try JSONEncoder(outputFormatting: .prettyPrinted).encodeLine([1]) }
        #expect(failure?.prettyPrinted != nil)
    }
}
