public import CasePaths
public import Foundation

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

    public var double: Double? {
        switch self {
        case .integer(let value): Double(value)
        case .unsignedInteger(let value): Double(value)
        case .number(let value): value
        case .null, .bool, .string, .array, .object: nil
        }
    }

    private var fields: [String: Self]? {
        switch self {
        case .object(let fields): fields
        default: nil
        }
    }

    public subscript(name: String) -> Self? { fields?[name] }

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
        case .unsignedInteger(let value):
            switch UInt64(exactly: value) {
            case let narrow?: try container.encode(narrow)
            case nil: try container.encode(value)
            }
        case .number(let value): try container.encode(value)
        case .string(let value): try container.encode(value)
        case .array(let value): try container.encode(value)
        case .object(let value): try container.encode(value)
        }
    }

    package static func number(in value: some SingleValueDecodingContainer) throws(any Error) -> Self? {
        func word<Word: FixedWidthInteger & Decodable>(_ type: Word.Type) -> Int128? { (try? value.decode(type)).map { word in Int128(word) } }
        func integer() -> Self? { (word(Int64.self) ?? word(UInt64.self) ?? word(Int128.self)).map(Self.integer) ?? (try? value.decode(UInt128.self)).map(Self.unsignedInteger) }
        return try value.decodeIfMatching(Double.self).map { number in (number.rounded(.towardZero) == number ? integer() : nil) ?? .number(number) }
    }

    private static func container(in value: some SingleValueDecodingContainer) throws(any Error) -> Self {
        try DecodingError.require(value.codingPath.count < maximumDepth, .dataCorrupted(.init(codingPath: value.codingPath, debugDescription: "JSON nests deeper than \(maximumDepth) levels")))
        return try value.decodeIfMatching([String: Self].self).map(Self.object) ?? .array(value.decode([Self].self))
    }
}

// --- [CONVERSION]

extension JSONValue {
    public init(encoding value: some Encodable, using encoder: JSONEncoder = JSONEncoder()) throws(CodingError) {
        self = try CodingError.catching(JSONDecoder().decode(Self.self, from: encoder.encode(value)), as: CodingError.init(classifying:))
    }

    public func decoded<Value: Decodable>(as type: Value.Type = Value.self, using decoder: JSONDecoder = JSONDecoder()) throws(CodingError) -> Value {
        try CodingError.catching(decoder.decode(type, from: JSONEncoder().encode(self)), as: CodingError.init(classifying:))
    }
}

// --- [FOUNDATION]

extension JSONValue {
    public init(_ number: NSNumber) {
        self =
            switch CFGetTypeID(number) {
            case CFBooleanGetTypeID(): .bool(number.boolValue)
            case _ where CFNumberIsFloatType(number): .number(number.doubleValue)
            default: .integer(Int64(exactly: number).map { Int128($0) } ?? Int128(number.uint64Value))
            }
    }

    public init(foundation value: Any) throws(CodingError) { self = try Self.converted(value, at: []) }

    private static func converted(_ value: Any, at path: [any CodingKey]) throws(CodingError) -> Self {
        func refusal(_ description: String) -> CodingError { .encoding(.invalidValue(value, .init(codingPath: path, debugDescription: description))) }
        func nested(_ value: Any, under key: some CodingKeyRepresentable) throws(CodingError) -> Self { try converted(value, at: path + [key.codingKey]) }
        return switch value {
        case is NSNull: .null
        case let number as NSNumber where !number.doubleValue.isFinite: throw refusal("JSON requires a finite number")
        case let number as NSNumber: Self(number)
        case let text as String: .string(text)
        case let date as Date: .string(date.formatted(.fractionalISO8601))
        case let data as Data: .string(data.base64EncodedString())
        case is [Any] where path.count >= maximumDepth, is [String: Any] where path.count >= maximumDepth: throw refusal("JSON nests deeper than \(maximumDepth) levels")
        case let items as [Any]: .array(try items.enumerated().map { index, item throws(CodingError) in try nested(item, under: index) })
        case let fields as [String: Any]: .object(try fields.mapKeyedValues { name, field throws(CodingError) in try nested(field, under: name) })
        default: throw refusal("JSON holds no \(type(of: value))")
        }
    }
}

// --- [MERGE_PATCH]

extension JSONValue {
    public func applying(_ patch: Self) -> Self {
        switch patch {
        case .object(let edits):
            let original = fields ?? [:]
            let changes = edits.lazy.filter { $0.value != .null }.map { key, value in (key, (original[key] ?? .null).applying(value)) }
            return .object(original.filter { edits[$0.key] != .null }.merging(changes) { _, replacement in replacement })
        default: return patch
        }
    }

    public func patch(to target: Self) throws(CodingError) -> Self? { try patch(to: target, comparingValuesBy: ==) }

    package func patch(to target: Self, comparingValuesBy equivalent: (Self, Self) -> Bool) throws(CodingError) -> Self? {
        switch target {
        case .object(let edited):
            let original = fields ?? [:]
            let changes = try edited.compactMapKeyedValues { key, value throws(CodingError) -> Self? in
                switch (original[key], value) {
                case (.null, .null): nil
                case (_, .null): throw .nullInMergePatch
                case (let previous, _): try (previous ?? .null).patch(to: value, comparingValuesBy: equivalent)
                }
            }
            let edits = changes.merging(original.keys.lazy.filter { edited[$0] == nil }.map { ($0, Self.null) }) { _, deletion in deletion }
            return edits.isEmpty && fields != nil ? nil : .object(edits)
        default: return equivalent(self, target) ? nil : target
        }
    }
}
