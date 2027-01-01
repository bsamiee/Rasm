internal import MemberwiseInit

// --- [TYPES] ---------------------------------------------------------------------------

public protocol SecondsCodable {
    init?(secondCount: Double?)

    var secondCount: Double? { get }
}

@MemberwiseInit(.public) @propertyWrapper public struct Seconds<Value> { public var wrappedValue: Value }

extension Seconds: Codable where Value: SecondsCodable {
    public init(from decoder: any Decoder) throws(any Error) {
        let container = try decoder.singleValueContainer()
        let value = try Value(secondCount: container.decode(Double?.self))
        self.init(wrappedValue: try DecodingError.require(value, or: .dataCorruptedError(in: container, debugDescription: "Invalid second count for \(Value.self)")))
    }

    public func encode(to encoder: any Encoder) throws(any Error) {
        var container = encoder.singleValueContainer()
        try container.encode(wrappedValue.secondCount)
    }
}

extension Seconds: Sendable where Value: Sendable {}
extension Seconds: Equatable where Value: Equatable {}
extension Seconds: Hashable where Value: Hashable {}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Duration: SecondsCodable {
    public init?(secondCount: Double?) {
        switch secondCount.flatMap({ count in Int64(exactly: (count * 1_000_000_000).rounded()) }) {
        case let nanoseconds?: self = .nanoseconds(nanoseconds)
        case nil: return nil
        }
    }

    public var secondCount: Double? { self / .seconds(1) }
}

extension Optional: SecondsCodable where Wrapped: SecondsCodable {
    public init?(secondCount: Double?) {
        switch (secondCount, secondCount.flatMap({ Wrapped(secondCount: $0) })) {
        case (.some, nil): return nil
        case (_, let value): self = value
        }
    }

    public var secondCount: Double? { flatMap(\.secondCount) }
}

extension KeyedDecodingContainer {
    public func decode<Value: SecondsCodable>(_ type: Seconds<Value?>.Type, forKey key: Key) throws(any Error) -> Seconds<Value?> {
        try decodeIfPresent(type, forKey: key) ?? Seconds(wrappedValue: nil)
    }
}
