public import CasePaths
internal import Foundation

// --- [TYPES] ---------------------------------------------------------------------------

@CasePathable @dynamicMemberLookup public enum JSONValue: Codable, Hashable, Sendable {
    case null
    case bool(Bool)
    case integer(Int128)
    case unsignedInteger(UInt128)
    case number(Double)
    case string(String)
    case array([Self])
    case object([String: Self])

    private static let maximumDepth = 128

    public init(from decoder: any Decoder) throws(any Error) {
        let value = try decoder.singleValueContainer()
        self =
            try value.decodeNil()
            ? .null : value.decodeIfMatching(String.self).map(Self.string) ?? Self.number(in: value) ?? value.decodeIfMatching(Bool.self).map(Self.bool) ?? Self.container(in: value)
    }

    private static func container(in value: some SingleValueDecodingContainer) throws(any Error) -> Self {
        switch value.codingPath.count {
        case maximumDepth...: throw DecodingError.dataCorrupted(.init(codingPath: value.codingPath, debugDescription: "JSON nests deeper than \(maximumDepth) levels"))
        default: try value.decodeIfMatching([String: Self].self).map(Self.object) ?? .array(value.decode([Self].self))
        }
    }

    private static func number(in value: some SingleValueDecodingContainer) throws(any Error) -> Self? {
        func exact<Integer: Decodable>(_ type: Integer.Type) -> Integer? { try? value.decode(type) }
        func integer() -> Self? {
            exact(Int64.self).map { .integer(Int128($0)) } ?? exact(UInt64.self).map { .integer(Int128($0)) } ?? exact(Int128.self).map(Self.integer) ?? exact(UInt128.self).map(Self.unsignedInteger)
        }
        return try value.decodeIfMatching(Double.self).map { number in (number.rounded(.towardZero) == number ? integer() : nil) ?? .number(number) }
    }

    public func encode(to encoder: any Encoder) throws(any Error) {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case .bool(let value): try container.encode(value)
        case .integer(let value):
            switch (Int64(exactly: value), UInt64(exactly: value)) {
            case (let value?, _): try container.encode(value)
            case (nil, let value?): try container.encode(value)
            case (nil, nil): try container.encode(value)
            }
        case .unsignedInteger(let value): try container.encode(value)
        case .number(let value): try container.encode(value)
        case .string(let value): try container.encode(value)
        case .array(let value): try container.encode(value)
        case .object(let value): try container.encode(value)
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [READERS]

extension JSONValue {
    public init(encoding value: some Encodable) throws(CodingError) { self = try CodingError.catching { try JSONDecoder().decode(Self.self, from: JSONEncoder().encode(value)) } }

    public func decoded<Value: Decodable>(as type: Value.Type = Value.self) throws(CodingError) -> Value {
        try CodingError.catching { try JSONDecoder().decode(type, from: JSONEncoder().encode(self)) }
    }

    public var double: Double? {
        switch self {
        case .integer(let value): Double(value)
        case .unsignedInteger(let value): Double(value)
        case .number(let value): value
        case .null, .bool, .string, .array, .object: nil
        }
    }

    public subscript(name: String) -> Self? { self.object?[name] }
}

// --- [MERGE_PATCH]

extension JSONValue {
    public func applying(_ patch: Self) -> Self {
        switch patch {
        case .object(let edits):
            let fields = self.object ?? [:]
            let changes = edits.compactMapKeyedValues { key, value in value == .null ? nil : (fields[key] ?? .null).applying(value) }
            return .object(fields.filter { edits[$0.key] != .null }.merging(changes) { _, replacement in replacement })
        default: return patch
        }
    }

    public func patch(to target: Self) throws(CodingError) -> Self? {
        switch target {
        case .object(let edited):
            let original = self.object
            let fields = original ?? [:]
            let changes = try edited.compactMapKeyedValues { key, value throws(CodingError) -> Self? in
                switch (fields[key], value) {
                case (.null, .null): nil
                case (_, .null): throw .nullInMergePatch
                case (let previous, _): try (previous ?? .null).patch(to: value)
                }
            }
            let edits = changes.merging(fields.keys.lazy.filter { edited[$0] == nil }.map { ($0, Self.null) }) { _, deletion in deletion }
            return edits.isEmpty && original != nil ? nil : .object(edits)
        default: return self == target ? nil : target
        }
    }
}
