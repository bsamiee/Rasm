// --- [TYPES] ---------------------------------------------------------------------------

public struct OneOrMany<Element> {
    public let elements: [Element]

    public init(_ elements: [Element]) { self.elements = elements }
}

extension OneOrMany: Decodable where Element: Decodable {
    public init(from decoder: any Decoder) throws(any Error) {
        let value = try decoder.singleValueContainer()
        elements = try value.decodeIfMatching([Element].self) ?? [value.decode(Element.self)]
    }
}

extension OneOrMany: Encodable where Element: Encodable {
    public func encode(to encoder: any Encoder) throws(any Error) {
        var value = encoder.singleValueContainer()
        switch (elements.first, elements.count) {
        case (let element?, 1): try value.encode(element)
        case (_, _): try value.encode(elements)
        }
    }
}

extension OneOrMany: Sendable where Element: Sendable {}

extension OneOrMany: Equatable where Element: Equatable {}

extension OneOrMany: Hashable where Element: Hashable {}

public enum OpenEnum<Known: RawRepresentable>: RawRepresentable {
    case known(Known)
    case unknown(Known.RawValue)

    public init(rawValue: Known.RawValue) { self = Known(rawValue: rawValue).map(Self.known) ?? .unknown(rawValue) }

    public var rawValue: Known.RawValue {
        switch self {
        case .known(let value): value.rawValue
        case .unknown(let value): value
        }
    }
}

extension OpenEnum: Sendable where Known: Sendable, Known.RawValue: Sendable {}

extension OpenEnum: Equatable where Known: Equatable, Known.RawValue: Equatable {}

extension OpenEnum: Hashable where Known: Hashable, Known.RawValue: Hashable {}

extension OpenEnum: Decodable where Known.RawValue: Decodable { public init(from decoder: any Decoder) throws(any Error) { self.init(rawValue: try Known.RawValue(from: decoder)) } }

extension OpenEnum: Encodable where Known.RawValue: Encodable { public func encode(to encoder: any Encoder) throws(any Error) { try rawValue.encode(to: encoder) } }

extension OpenEnum: CodingKeyRepresentable where Known.RawValue: CodingKeyRepresentable {
    public var codingKey: any CodingKey { rawValue.codingKey }

    public init?<Key: CodingKey>(codingKey: Key) {
        switch Known.RawValue(codingKey: codingKey) {
        case let rawValue?: self.init(rawValue: rawValue)
        case nil: return nil
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SingleValueDecodingContainer {
    public func decodeIfMatching<Value: Decodable>(_ type: Value.Type) throws(any Error) -> Value? {
        do { return try decode(type) } catch DecodingError.typeMismatch(_, let context) where context.codingPath.count == codingPath.count { return nil } catch DecodingError.valueNotFound(
            _, let context) where context.codingPath.count == codingPath.count
        { return nil }
    }
}

extension KeyedDecodingContainer {
    public func decode<Value: Decodable>(forKey key: Key, as type: Value.Type = Value.self) throws(any Error) -> Value { try decode(type, forKey: key) }

    public func decode<Value: Decodable>(forKey key: Key, as _: Value?.Type = Value?.self) throws(any Error) -> Value? { try decodeIfPresent(Value.self, forKey: key) }

    public func decode<Value: Decodable>(forKey key: Key, as type: Value.Type = Value.self, default value: @autoclosure () -> Value) throws(any Error) -> Value {
        contains(key) ? try decode(type, forKey: key) : value()
    }
}
