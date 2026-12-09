import AsyncAlgorithms
import CustomDump
import Foundation
import PropertyBased
import Testing

@testable import Encoding

// --- [MODELS] --------------------------------------------------------------------------

private struct Numbered: Codable, Equatable, Sendable {
    let number: Int
}

private struct Matched: Decodable {
    let number: Double?

    init(from decoder: any Decoder) throws { number = try decoder.singleValueContainer().decodeIfMatching(Double.self) }
}

private struct Stamp: Encodable {
    let path: String
    let at: Date
}

private enum Role: String, Sendable {
    case button = "AXButton"
}

private enum Event: Encodable {
    private enum CodingKeys: CodingKey {
        case window, title
    }

    case opened(Numbered)
    case moved(window: Int, title: String?)
    case closed

    func encode(to encoder: any Encoder) throws {
        switch self {
            case .opened(let numbered):
                try encoder.encodeTag("opened")
                try numbered.encode(to: encoder)
            case .moved(let window, let title):
                var fields = try encoder.encodeTag("moved", keyedBy: CodingKeys.self)
                try fields.encode(window, forKey: .window)
                try fields.encodeIfPresent(title, forKey: .title)
            case .closed:
                try encoder.encodeTag("closed")
        }
    }
}

private struct NonFiniteSample: Encodable {
    let double: Double
    let float: Float
    let nested: [Double]
    let at: Date
}

private struct SampleFailure: ModuleError {
    enum Reason: Sendable {
        case failed(Int)
    }

    let subject: String
    let reason: Reason
}

private struct ChainedError: CustomNSError, LocalizedError {
    let label: String
    let underlying: (any Error)?

    var errorDescription: String? { label }

    var errorUserInfo: [String: Any] { underlying.map { error in [NSUnderlyingErrorKey: error] } ?? [:] }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

private func nested(_ depth: Int) -> Data { Data((String(repeating: "[", count: depth) + String(repeating: "]", count: depth)).utf8) }

@Suite
struct HexTests {
    @Test
    func roundTrip() async {
        await propertyCheck(input: Gen<UInt8>.value().array(of: 0...64), Gen.bool) { bytes, uppercase in
            expectNoDifference(Hex.decode(Hex.encode(bytes, uppercase: uppercase)), bytes)
        }
    }

    @Test(arguments: [("", ""), ("f", "66"), ("fo", "666F"), ("foo", "666F6F"), ("foob", "666F6F62"), ("fooba", "666F6F6261"), ("foobar", "666F6F626172")] as [(String, String)])
    func matchesTheBase16Vectors(text: String, hex: String) {
        expectNoDifference(Hex.encode(Array(text.utf8), uppercase: true), hex)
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
    func refusesNestingDeeperThanOneHundredTwentyEightLevels() throws {
        _ = try JSONDecoder().decode(JSONValue.self, from: nested(128))
        switch #expect(throws: DecodingError.self, performing: { try JSONDecoder().decode(JSONValue.self, from: nested(129)) }) {
            case .dataCorrupted, nil: break
            case let error?: Issue.record("nesting of 129 levels refused as \(error) in place of dataCorrupted")
        }
    }

    @Test
    func decodesOnlyAMatchingType() throws {
        expectNoDifference(try JSONDecoder().decode([Matched].self, from: Data(#"[1.5,"x",true,[2],{}]"#.utf8)).map(\.number), [1.5, nil, nil, nil, nil])
        switch #expect(throws: DecodingError.self, performing: { try JSONDecoder().decode([Matched].self, from: Data("[null]".utf8)) }) {
            case .valueNotFound, nil: break
            case let error?: Issue.record("null refused as \(error) in place of valueNotFound")
        }
    }

    @Test
    func keepsUnknownSpellings() throws {
        let read = try JSONDecoder().decode([Lenient<Role>].self, from: Data(#"["AXButton","AXSplitter"]"#.utf8))
        expectNoDifference(read.map(\.rawValue), ["AXButton", "AXSplitter"])
        expectNoDifference(read.map { role in if case .known(.button) = role { true } else { false } }, [true, false])
    }

    @Test
    func keepsFieldsBesideKnownKeys() throws {
        let document = try JSONDecoder().decode(JSONDocument<Numbered>.self, from: Data(#"{"number":1,"extra":"kept"}"#.utf8))
        expectNoDifference(document.fields, ["number": .integer(1), "extra": .string("kept")])
        expectNoDifference(document.known, Numbered(number: 1))
    }
}

@Suite
struct CaseEncodingTests {
    @Test
    func tagsEachValueWithItsCaseBesideItsFieldsAndOmitsAbsentOnes() throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let events: [Event] = [.opened(Numbered(number: 3)), .moved(window: 7, title: "Untitled"), .moved(window: 7, title: nil), .closed]
        expectNoDifference(
            String(data: try encoder.encode(events), encoding: .utf8),
            #"[{"_tag":"opened","number":3},{"_tag":"moved","title":"Untitled","window":7},{"_tag":"moved","window":7},{"_tag":"closed"}]"#,
        )
    }

    @Test
    func encodesResultsAsBareSuccessOrDollarError() throws {
        let encoder = JSONLines.encoder(sortedKeys: true)
        let ok = try encoder.encode(EncodedResult(Result<Numbered, SampleFailure>.success(Numbered(number: 4))))
        expectNoDifference(String(data: ok, encoding: .utf8), #"{"number":4}"#)
        let failed = try encoder.encode(EncodedResult(Result<Numbered, SampleFailure>.failure(SampleFailure(subject: "item", reason: .failed(2)))))
        expectNoDifference(
            String(data: failed, encoding: .utf8),
            #"{"$error":{"_tag":"SampleFailure","message":"item failed 2","reason":"failed","subject":"item","values":["2"]}}"#,
        )
    }

    @Test
    func capsEncodedErrorCausesAtDepthTwo() throws {
        let deep = ChainedError(label: "d0", underlying: ChainedError(label: "d1", underlying: ChainedError(label: "d2", underlying: ChainedError(label: "d3", underlying: nil))))
        let decoded = try JSONDecoder().decode(
            JSONValue.self,
            from: JSONLines.encoder(sortedKeys: true).encode(EncodedError(error: deep)),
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
    }
}

@Suite
struct JSONLinesTests {
    @Test(arguments: [("{}\n\n[1]\n\"tail\"", ["{}", "", "[1]", "\"tail\""]), ("{}\n", ["{}"]), ("", [])] as [(String, [String?])])
    func splitsAtNewlines(text: String, expected: [String?]) async throws {
        var lines: [String?] = []
        for try await line in JSONLines.chunks([Data(text.utf8)].async) { lines.append(String(data: line, encoding: .utf8)) }
        expectNoDifference(lines, expected)
    }

    @Test
    func writesOneSortedLineWithFractionalSecondDates() throws {
        let line = try JSONLines.encode(Stamp(path: "a/b", at: Date(timeIntervalSince1970: 0.25)), using: JSONLines.encoder(sortedKeys: true))
        expectNoDifference(String(data: line, encoding: .utf8), "{\"at\":\"1970-01-01T00:00:00.250Z\",\"path\":\"a/b\"}\n")
    }

    @Test
    func coercesNonFiniteFloatsAndDoublesToZero() throws {
        let line = try JSONLines.encode(
            NonFiniteSample(double: .infinity, float: .nan, nested: [-.infinity, 1.5], at: Date(timeIntervalSince1970: 0)),
            using: JSONLines.encoder(sortedKeys: true),
        )
        expectNoDifference(String(data: line, encoding: .utf8), "{\"at\":\"1970-01-01T00:00:00.000Z\",\"double\":0,\"float\":0,\"nested\":[0,1.5]}\n")
    }
}
