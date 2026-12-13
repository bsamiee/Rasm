public import Foundation
internal import _Concurrency

// --- [MODELS] --------------------------------------------------------------------------

public enum JSONValue: Codable, DecodableWithConfiguration, EncodableWithConfiguration, Hashable, Sendable {
    // --- [CONFIGURATION]

    public struct CodingConfiguration: Equatable, Sendable {
        public var maximumDepth: Int

        public init(maximumDepth: Int = 128) { self.maximumDepth = maximumDepth }
    }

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

    public init(from decoder: any Decoder) throws(DecodingError) { try self.init(from: decoder, configuration: CodingConfiguration()) }

    public init(from decoder: any Decoder, configuration: CodingConfiguration) throws(DecodingError) {
        let context = JSONDecodingNode.Context(rootDepth: decoder.codingPath.count, maximumDepth: max(0, configuration.maximumDepth))
        self = try JSONDecodingNode.$context.withValue(context) { Result { () throws(DecodingError) in try JSONDecodingNode(from: decoder).value } }.get()
    }

    public func encode(to encoder: any Encoder) throws(EncodingError) { try encode(to: encoder, configuration: CodingConfiguration()) }

    public func encode(to encoder: any Encoder, configuration: CodingConfiguration) throws(EncodingError) {
        try JSONEncodingNode(value: self, depth: 0, maximumDepth: max(0, configuration.maximumDepth)).encode(to: encoder)
    }
}

private struct JSONDecodingNode: Decodable {
    struct Context: Sendable {
        let rootDepth: Int
        let maximumDepth: Int
    }

    @TaskLocal static var context = Context(rootDepth: 0, maximumDepth: 128)
    let value: JSONValue

    init(from decoder: any Decoder) throws(DecodingError) {
        let path = decoder.codingPath
        let limits = Self.context
        let container =
            switch path.count - limits.rootDepth {
            case limits.maximumDepth...: throw .dataCorrupted(.init(codingPath: path, debugDescription: "JSON exceeds \(limits.maximumDepth) levels"))
            default: try DecodingError.converting(at: path) { try decoder.singleValueContainer() }
            }
        let scalar = try DecodingError.converting(at: path) {
            container.decodeNil()
                ? JSONValue.null : try container.decodeIfMatching(Bool.self).map(JSONValue.bool) ?? container.decodeIfMatching(String.self).map(JSONValue.string) ?? Self.number(from: container)
        }
        switch scalar {
        case let scalar?: value = scalar
        case nil:
            let elements: [Self]? =
                switch Result(catching: { try [Self](from: decoder) }) {
                case .success(let decoded): decoded
                case .failure(DecodingError.typeMismatch(_, let context)) where context.isAt(path): nil
                case .failure(let error): throw .init(from: error, at: path)
                }
            do {
                value =
                    switch elements {
                    case let elements?: .array(elements.map(\.value))
                    case nil: .object(try container.decode([String: Self].self).mapValues(\.value))
                    }
            } catch { throw .init(from: error, at: path) }
        }
    }

    private static func number(from container: some SingleValueDecodingContainer) throws(DecodingError) -> JSONValue? {
        let integer = try decodeNumeric(Int128.self, from: container).map { value in
            switch value {
            case (Int128(Int64.max) + 1)...Int128(UInt64.max): JSONValue.unsignedInteger(UInt128(value))
            default: JSONValue.integer(value)
            }
        }
        let exact =
            switch integer {
            case .some: integer
            case nil: try decodeNumeric(UInt128.self, from: container).map(JSONValue.unsignedInteger)
            }
        return switch exact {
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

    private static func decodeNumeric<Number: Decodable>(_ type: Number.Type, from container: some SingleValueDecodingContainer) throws(DecodingError) -> Number? {
        switch Result(catching: { () throws(DecodingError) in try DecodingError.converting(at: container.codingPath) { try container.decode(type) } }) {
        case .success(let value): value
        case .failure(.typeMismatch(_, let context)) where context.isAt(container.codingPath): nil
        case .failure(.dataCorrupted(let context)) where context.isAt(container.codingPath): nil
        case .failure(let error): throw error
        }
    }
}

private struct JSONEncodingNode: Encodable {
    let value: JSONValue
    let depth: Int
    let maximumDepth: Int

    func encode(to encoder: any Encoder) throws(EncodingError) {
        try EncodingError.converting(value, at: encoder.codingPath) {
            var container = encoder.singleValueContainer()
            switch value {
            case _ where depth >= maximumDepth: throw EncodingError.invalidValue(value, .init(codingPath: encoder.codingPath, debugDescription: "JSON exceeds \(maximumDepth) levels"))
            case .null: try container.encodeNil()
            case .bool(let flag): try container.encode(flag)
            case .integer(let integer): try container.encode(integer)
            case .unsignedInteger(let integer): try container.encode(integer)
            case .number(let number) where number.isFinite: try container.encode(number)
            case .number: throw EncodingError.invalidValue(value, .init(codingPath: encoder.codingPath, debugDescription: "JSON numbers must be finite"))
            case .string(let text): try container.encode(text)
            case .array(let elements): try container.encode(elements.map { Self(value: $0, depth: depth + 1, maximumDepth: maximumDepth) })
            case .object(let fields): try container.encode(fields.mapValues { Self(value: $0, depth: depth + 1, maximumDepth: maximumDepth) })
            }
        }
    }
}
