internal import MemberwiseInit

// --- [TYPES] ---------------------------------------------------------------------------

public protocol SecondsCodable {
    init?(secondCount: Double?)
    var secondCount: Double? { get }
}

@MemberwiseInit(.public) @propertyWrapper public struct Seconds<Value> {
    public var wrappedValue: Value
}

extension Seconds: Decodable where Value: SecondsCodable {
    public init(from decoder: any Decoder) throws(any Error) {
        let container = try decoder.singleValueContainer()
        let value = Value(secondCount: container.decodeNil() ? nil : try container.decode(Double.self))
        self.init(wrappedValue: try DecodingError.require(value, or: .dataCorruptedError(in: container, debugDescription: "Invalid second count for \(Value.self)")))
    }
}

extension Seconds: Encodable where Value: SecondsCodable {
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

extension Optional: SecondsCodable where Wrapped == Duration {
    public init?(secondCount: Double?) {
        let duration = Duration(secondCount: secondCount)
        switch (secondCount, duration) {
        case (.some, nil): return nil
        case (_, _): self = duration
        }
    }

    public var secondCount: Double? { flatMap(\.secondCount) }
}

extension KeyedDecodingContainer {
    public func decode(_ type: Seconds<Duration?>.Type, forKey key: Key) throws(any Error) -> Seconds<Duration?> { try decodeIfPresent(type, forKey: key) ?? Seconds(wrappedValue: nil) }
}
