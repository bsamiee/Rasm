private import Foundation

// --- [MODELS] --------------------------------------------------------------------------

public enum JSONValue: Codable, Hashable, Sendable {
    // --- [CONSTANTS]

    private static let maximumDepth = 128

    // --- [CASES]

    case null
    case bool(Bool)
    case integer(Int64)
    case unsignedInteger(UInt64)
    case number(Double)
    case string(String)
    case array([Self])
    case object([String: Self])

    // --- [CODING]

    public init(from decoder: any Decoder) throws {
        guard decoder.codingPath.count < Self.maximumDepth else {
            throw DecodingError.dataCorrupted(DecodingError.Context(codingPath: decoder.codingPath, debugDescription: "JSON nests deeper than \(Self.maximumDepth) levels"))
        }
        let container = try decoder.singleValueContainer()
        self =
            if container.decodeNil() {
                .null
            } else {
                try container.decodeIfMatching(Bool.self).map(Self.bool) ?? Self.decodeNumber(from: container)
                    ?? container.decodeIfMatching(String.self).map(Self.string)
                    ?? container.decodeIfMatching([Self].self).map(Self.array) ?? .object(container.decode([String: Self].self))
            }
    }

    private static func decodeNumber(from container: some SingleValueDecodingContainer) throws -> Self? {
        guard let number = try container.decodeIfMatching(Double.self) else { return nil }
        func decodeExact<Value: Decodable>(_ type: Value.Type) throws -> Value? {
            switch Result(catching: { try container.decode(type) }) {
                case .success(let value): value
                case .failure(let error as DecodingError):
                    switch error {
                        case .dataCorrupted, .typeMismatch: nil
                        default: throw error
                    }
                case .failure(let error) where (error as NSError).domain == "Foundation.JSONError": nil
                case .failure(let error): throw error
            }
        }
        return try decodeExact(Int64.self).map(Self.integer)
            ?? decodeExact(UInt64.self).map(Self.unsignedInteger)
            ?? .number(number)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
            case .null: try container.encodeNil()
            case .bool(let flag): try container.encode(flag)
            case .integer(let integer): try container.encode(integer)
            case .unsignedInteger(let integer): try container.encode(integer)
            case .number(let number): try container.encode(number)
            case .string(let text): try container.encode(text)
            case .array(let elements): try container.encode(elements)
            case .object(let fields): try container.encode(fields)
        }
    }
}
