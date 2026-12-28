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

// --- [TESTS] ---------------------------------------------------------------------------

struct DefaultedCodingTests {
    @Test func aFieldTheTextLeavesOutKeepsItsDefault() throws {
        var expected = Policy(id: 7)
        expected.nested.gap = 2
        expectNoDifference(try decoded(Policy.self, #"{"id": 7, "nested": {"gap": 2}}"#), expected)
    }

    @Test func aDefaultTurnedOffStaysOffAcrossARoundTrip() throws {
        var policy = Policy(id: 7)
        policy.command = nil
        expectNoDifference(try JSONDecoder().decode(Policy.self, from: JSONEncoder().encode(policy)), policy)
    }

    @Test func aFieldWithoutADefaultIsAskedFor() {
        let failure = #expect(throws: DecodingError.self) { try decoded(Policy.self, #"{"command": "close"}"#) }
        switch failure {
        case .keyNotFound(let key, _): expectNoDifference(key.stringValue, "id")
        default: Issue.record("Expected a missing key, found \(String(describing: failure))")
        }
    }

    @Test func aFieldOfTheWrongKindIsRefusedAndNotReplacedByItsDefault() {
        #expect(throws: DecodingError.self) { try decoded(Policy.self, #"{"id": 7, "nested": {"gap": "wide"}}"#) }
        #expect(throws: DecodingError.self) { try decoded(Policy.self, #"{"id": 7, "nested": null}"#) }
    }

    @Test func aNumberReadPassesTheLimitOfItsField() throws { expectNoDifference(try decoded(Policy.self, #"{"id": 7, "columns": -3}"#).columns, 1) }

    @Test func aStructWithKeysOfItsOwnIsWrittenUnderThem() throws {
        expectNoDifference(try json(Renamed(speed: 2, cached: true), using: JSONEncoder()), #"{"velocity":2}"#)
        expectNoDifference(try decoded(Renamed.self, #"{"velocity": 2, "cached": true}"#), Renamed(speed: 2))
    }
}
