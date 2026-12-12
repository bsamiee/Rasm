// --- [MODELS] --------------------------------------------------------------------------

package struct OneOrMany<Element: Decodable>: Decodable {
    package let elements: [Element]

    package init(from decoder: any Decoder) throws {
        let value = try decoder.singleValueContainer()
        elements = value.decodeNil() ? [try value.decode(Element.self)] : try value.decodeIfMatching([Element].self) ?? [value.decode(Element.self)]
    }
}

public enum Lenient<Known: RawRepresentable & Sendable>: RawRepresentable, Codable, Sendable where Known.RawValue: Codable & Sendable {
    case known(Known)
    case unknown(Known.RawValue)

    public init(rawValue: Known.RawValue) { self = Known(rawValue: rawValue).map(Self.known) ?? .unknown(rawValue) }

    public init(from decoder: any Decoder) throws { self.init(rawValue: try decoder.singleValueContainer().decode(Known.RawValue.self)) }

    public var rawValue: Known.RawValue {
        switch self {
        case .known(let value): value.rawValue
        case .unknown(let value): value
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

extension Lenient: Equatable where Known: Equatable, Known.RawValue: Equatable {}

extension Lenient: Hashable where Known: Hashable, Known.RawValue: Hashable {}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SingleValueDecodingContainer {
    public func decodeIfMatching<Value: Decodable>(_ type: Value.Type) throws -> Value? {
        switch Result(catching: { try decode(type) }) {
        case .success(let value): value
        case .failure(DecodingError.typeMismatch(_, let context))
        where context.codingPath.elementsEqual(codingPath, by: { actual, expected in actual.stringValue == expected.stringValue && actual.intValue == expected.intValue }): nil
        case .failure(let error): throw error
        }
    }
}
