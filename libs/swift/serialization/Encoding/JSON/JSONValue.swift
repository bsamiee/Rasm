internal import _Concurrency

// --- [CONSTANTS] -----------------------------------------------------------------------

private let maximumJSONDepth = 128

// --- [MODELS] --------------------------------------------------------------------------

public enum JSONValue: Codable, Hashable, Sendable {
    // --- [CASES]

    case null
    case bool(Bool)
    case integer(Int128)
    case unsignedInteger(UInt128)
    case number(Double)
    case string(String)
    case array([Self])
    case object([String: Self])

    // --- [CODING]

    public init(from decoder: any Decoder) throws(DecodingError) {
        self = try JSONDecodingNode.$rootDepth.withValue(decoder.codingPath.count) { Result { () throws(DecodingError) in try JSONDecodingNode(from: decoder).value } }.get()
    }

    public func encode(to encoder: any Encoder) throws(EncodingError) { try JSONEncodingNode(value: self, depth: 0).encode(to: encoder) }
}

private struct JSONDecodingNode: Decodable {
    @TaskLocal static var rootDepth = 0
    let value: JSONValue

    init(from decoder: any Decoder) throws(DecodingError) {
        let path = decoder.codingPath
        value =
            switch path.count - Self.rootDepth {
            case maximumJSONDepth...: throw .dataCorrupted(.init(codingPath: path, debugDescription: "JSON exceeds \(maximumJSONDepth) levels"))
            default:
                try DecodingError.converting(at: path) {
                    let container = try decoder.singleValueContainer()
                    return container.decodeNil()
                        ? .null
                        : try container.decodeIfMatching(Bool.self).map(JSONValue.bool) ?? container.decodeIfMatching(String.self).map(JSONValue.string) ?? Self.number(from: container)
                            ?? container.decodeIfMatching([Self].self).map { .array($0.map(\.value)) } ?? .object(container.decode([String: Self].self).mapValues(\.value))
                }
            }
    }

    private static func number(from container: some SingleValueDecodingContainer) throws(DecodingError) -> JSONValue? {
        let integer = (try? container.decode(Int128.self)).map { value in
            switch value {
            case (Int128(Int64.max) + 1)...Int128(UInt64.max): JSONValue.unsignedInteger(UInt128(value))
            default: JSONValue.integer(value)
            }
        }
        return switch integer ?? (try? container.decode(UInt128.self)).map(JSONValue.unsignedInteger) {
        case let number?: number
        case nil:
            try container.decodeIfMatching(Double.self).map { number throws(DecodingError) in
                switch number {
                case -Double.greatestFiniteMagnitude...Double.greatestFiniteMagnitude: .number(number)
                default: throw .dataCorrupted(.init(codingPath: container.codingPath, debugDescription: "JSON numbers must be finite"))
                }
            }
        }
    }
}

private struct JSONEncodingNode: Encodable {
    let value: JSONValue
    let depth: Int

    func encode(to encoder: any Encoder) throws(EncodingError) {
        try EncodingError.converting(value, at: encoder.codingPath) {
            var container = encoder.singleValueContainer()
            switch value {
            case _ where depth >= maximumJSONDepth: throw EncodingError.invalidValue(value, .init(codingPath: encoder.codingPath, debugDescription: "JSON exceeds \(maximumJSONDepth) levels"))
            case .null: try container.encodeNil()
            case .bool(let flag): try container.encode(flag)
            case .integer(let integer): try container.encode(integer)
            case .unsignedInteger(let integer): try container.encode(integer)
            case .number(let number) where number.isFinite: try container.encode(number)
            case .number: throw EncodingError.invalidValue(value, .init(codingPath: encoder.codingPath, debugDescription: "JSON numbers must be finite"))
            case .string(let text): try container.encode(text)
            case .array(let elements): try container.encode(elements.map { Self(value: $0, depth: depth + 1) })
            case .object(let fields): try container.encode(fields.mapValues { Self(value: $0, depth: depth + 1) })
            }
        }
    }
}
