// --- [TYPES] ---------------------------------------------------------------------------

public struct OneOrMany<Element: Decodable>: Decodable {
    public let elements: [Element]

    public init(from decoder: any Decoder) throws(any Error) {
        let value = try decoder.singleValueContainer()
        elements = value.decodeNil() ? [try value.decode(Element.self)] : try value.decodeIfMatching([Element].self) ?? [value.decode(Element.self)]
    }
}

extension OneOrMany: Sendable where Element: Sendable {}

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

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SingleValueDecodingContainer {
    public func decodeIfMatching<Value: Decodable>(_ type: Value.Type) throws(any Error) -> Value? {
        do { return try decode(type) } catch DecodingError.typeMismatch(_, let context) where context.codingPath.elementsEqual(codingPath, by: { $0.stringValue == $1.stringValue }) { return nil }
    }
}

extension KeyedDecodingContainer {
    public func decode<Value: Decodable>(forKey key: Key, as _: Value.Type = Value.self) throws(any Error) -> Value { try decode(Value.self, forKey: key) }

    public func decode<Value: Decodable>(forKey key: Key, as _: Value?.Type = Value?.self) throws(any Error) -> Value? { try decodeIfPresent(Value.self, forKey: key) }

    public func decode<Value: Decodable>(forKey key: Key, default value: Value) throws(any Error) -> Value { contains(key) ? try decode(Value.self, forKey: key) : value }
}
