internal import CustomDump
internal import Encoding
internal import Foundation
internal import Testing

// --- [FIXTURES] ------------------------------------------------------------------------

@propertyWrapper private struct Positive: Codable, Equatable {
    private var stored: Int

    init(wrappedValue: Int) { stored = max(1, wrappedValue) }

    var wrappedValue: Int {
        get { stored }
        set { stored = max(1, newValue) }
    }
}

@DefaultedCodable private struct Nested: Equatable {
    var width = 24.0
    var gap = 8.0
}

@DefaultedCodable private struct Policy: Equatable {
    static let shared = Self(id: 0)

    let id: Int
    var nested = Nested()
    var command: String? = "maximize"
    var title: String?
    @Positive var columns = 4
    var area: Double { nested.width * nested.gap }
}

@DefaultedCodable private struct Renamed: Equatable {
    enum CodingKeys: String, CodingKey { case speed = "velocity" }

    var speed = 1.0
    var cached = false
}

private func decoded<Value: Decodable>(_ text: String, as _: Value.Type = Value.self) throws -> Value { try JSONDecoder().decode(Value.self, from: Data(text.utf8)) }

// --- [TESTS] ---------------------------------------------------------------------------

struct DefaultedCodingTests {
    @Test func aFieldTheTextLeavesOutKeepsItsDefault() throws {
        var expected = Policy(id: 7)
        expected.nested.gap = 2
        expectNoDifference(try decoded(#"{"id": 7, "nested": {"gap": 2}}"#), expected)
    }

    @Test func aDefaultTurnedOffStaysOffAcrossARoundTrip() throws {
        var policy = Policy(id: 7)
        policy.command = nil
        expectNoDifference(try JSONDecoder().decode(Policy.self, from: JSONEncoder().encode(policy)), policy)
    }

    @Test func aFieldWithoutADefaultIsAskedFor() {
        let failure = #expect(throws: DecodingError.self) { try decoded(#"{"command": "close"}"#, as: Policy.self) }
        switch failure {
        case .keyNotFound(let key, _): expectNoDifference(key.stringValue, "id")
        default: Issue.record("Expected a missing key, found \(String(describing: failure))")
        }
    }

    @Test func aFieldOfTheWrongKindIsRefusedAndNotReplacedByItsDefault() {
        #expect(throws: DecodingError.self) { try decoded(#"{"id": 7, "nested": {"gap": "wide"}}"#, as: Policy.self) }
        #expect(throws: DecodingError.self) { try decoded(#"{"id": 7, "nested": null}"#, as: Policy.self) }
    }

    @Test func aNumberReadPassesTheLimitOfItsField() throws { expectNoDifference(try decoded(#"{"id": 7, "columns": -3}"#, as: Policy.self).columns, 1) }

    @Test func aStructWithKeysOfItsOwnIsWrittenUnderThem() throws {
        expectNoDifference(String(decoding: try JSONEncoder().encode(Renamed(speed: 2, cached: true)), as: UTF8.self), #"{"velocity":2}"#)
        expectNoDifference(try decoded(#"{"velocity": 2, "cached": true}"#), Renamed(speed: 2))
    }
}
