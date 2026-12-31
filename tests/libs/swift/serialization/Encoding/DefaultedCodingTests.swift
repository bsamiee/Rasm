internal import CustomDump
internal import Encoding
internal import Foundation
internal import TestSupport
internal import Testing

// --- [FIXTURES] ------------------------------------------------------------------------

private enum WriteScope { @TaskLocal static var writes: Recorded<Int>? }

@propertyWrapper private struct Positive: Codable, Equatable {
    private var stored: Int

    init(wrappedValue: Int) { stored = max(1, wrappedValue) }

    var wrappedValue: Int {
        get { stored }
        set {
            WriteScope.writes?.append(newValue)
            stored = max(1, newValue)
        }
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

@DefaultedCodable private struct EmptyKeys: Equatable {
    enum CodingKeys: CodingKey {}

    var cached = false
}

private enum Uncodable: Equatable {}

@DefaultedCodable private struct Named<T: Equatable>: Equatable {
    let name: String
    var value: T? = nil

    init(name: String, value: T? = nil) { (self.name, self.value) = (name, value) }

    init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        name = try fields.decode(forKey: .name)
        value = nil
    }
}

private struct CustomSpan: SecondsCodable, Equatable {
    let raw: Double

    init(raw: Double) { self.raw = raw }

    init?(secondCount: Double?) {
        switch secondCount {
        case let value? where value.isFinite: raw = value
        default: return nil
        }
    }

    var secondCount: Double? { raw }
}

@DefaultedCodable private struct TimedRecord: Equatable {
    @Seconds var interval: Duration?
    @Seconds(wrappedValue: .seconds(1)) var limit: Duration?
}

@DefaultedCodable private struct GenericSeconds<T: Equatable>: Equatable { @Seconds var span: T }

// --- [TESTS] ---------------------------------------------------------------------------

struct DefaultedCodingTests {
    @Test func keepsDefaultsClearsExplicitNullsAndInvokesWrapperSetterOnlyWhenPresent() throws {
        let writes = Recorded<Int>()
        try WriteScope.$writes.withValue(writes) {
            var expected = Policy(id: 7)
            expected.nested.gap = 2
            expectNoDifference(try decoded(Policy.self, #"{"id": 7, "nested": {"gap": 2}}"#), expected)
            expectNoDifference(writes.elements, [])

            let decodedPolicy = try decoded(Policy.self, #"{"id": 7, "columns": -3, "command": null}"#)
            expectNoDifference(writes.elements, [-3])
            expectNoDifference(decodedPolicy.columns, 1)
            expectNoDifference(decodedPolicy.command, nil)
            expectNoDifference(try JSONDecoder().decode(Policy.self, from: JSONEncoder().encode(decodedPolicy)), decodedPolicy)
            expectNoDifference(try json(decodedPolicy), #"{"columns":1,"command":null,"id":7,"nested":{"gap":8,"width":24},"title":null}"#)
        }
    }

    @Test func refusesMissingRequiredAndWrongKindValues() {
        let failure = #expect(throws: DecodingError.self) { try decoded(Policy.self, #"{"command": "close"}"#) }
        switch failure {
        case .keyNotFound(let key, _): expectNoDifference(key.stringValue, "id")
        default: Issue.record("Expected a missing key, found \(String(describing: failure))")
        }
        #expect(throws: DecodingError.self) { try decoded(Policy.self, #"{"id": 7, "nested": {"gap": "wide"}}"#) }
        #expect(throws: DecodingError.self) { try decoded(Policy.self, #"{"id": 7, "nested": null}"#) }
    }

    @Test func respectsExplicitEmptyAndRenamedCodingKeysAndPartialGenericWitnesses() throws {
        expectNoDifference(try json(Renamed(speed: 2, cached: true), using: JSONEncoder()), #"{"velocity":2}"#)
        expectNoDifference(try decoded(Renamed.self, #"{"velocity": 2, "cached": true}"#), Renamed(speed: 2))
        expectNoDifference(try decoded(EmptyKeys.self, #"{"cached": true}"#), EmptyKeys(cached: false))
        expectNoDifference(try json(EmptyKeys(cached: true)), "{}")
        #expect(throws: DecodingError.self) { try decoded(EmptyKeys.self, "[]") }
        expectNoDifference(try decoded(Named<Uncodable>.self, #"{"name": "a"}"#), Named<Uncodable>(name: "a", value: nil))
        expectNoDifference(try json(Named<Int>(name: "a", value: nil)), #"{"name":"a","value":null}"#)
    }

    @Test func readsAndWritesSecondsWrappersWithDefaultsAndCustomConformer() throws {
        expectNoDifference(try decoded(TimedRecord.self, "{}"), TimedRecord(interval: nil))
        let explicit = try decoded(TimedRecord.self, #"{"interval": 0.033, "limit": null}"#)
        expectNoDifference(explicit, TimedRecord(interval: .milliseconds(33), limit: .init(wrappedValue: nil)))
        expectNoDifference(try json(explicit), #"{"interval":0.033,"limit":null}"#)
        #expect(throws: DecodingError.self) { try decoded(TimedRecord.self, #"{"limit": "soon"}"#) }
        let generic = try decoded(GenericSeconds<CustomSpan>.self, #"{"span": 1.5}"#)
        expectNoDifference(generic, GenericSeconds(span: CustomSpan(raw: 1.5)))
        expectNoDifference(try json(generic), #"{"span":1.5}"#)
    }
}
