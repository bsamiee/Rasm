internal import Foundation

// --- [TYPES] ---------------------------------------------------------------------------

@attached(extension, conformances: Codable, names: named(CodingKeys), named(encode(to:)), named(init(from:))) public macro DefaultedCodable() =
    #externalMacro(module: "EncodingMacros", type: "DefaultedCodableMacro")

// --- [OPERATIONS] ----------------------------------------------------------------------

package func decodedProperty<Value>(_ value: Any, as _: Value.Type = Value.self) -> Value? {
    switch Value.self {
    case is Bool.Type: (value as? NSNumber).flatMap { CFGetTypeID($0) == CFBooleanGetTypeID() ? $0 as? Value : nil }
    case is any BinaryInteger.Type, is Double.Type: (value as? NSNumber).flatMap { CFGetTypeID($0) == CFNumberGetTypeID() && $0.doubleValue.isFinite ? $0 as? Value : nil }
    default: value as? Value
    }
}

extension Decoder {
    public func decode<Value: Comparable & Decodable>(within limits: some RangeExpression<Value>) throws(any Error) -> Value {
        let container = try singleValueContainer()
        let value = try container.decode(Value.self)
        try DecodingError.require(limits.contains(value), .dataCorruptedError(in: container, debugDescription: "\(value) lies outside \(limits)"))
        return value
    }

    public func rejectUnknownKeys<Key: CodingKey>(_: Key.Type) throws(any Error) {
        let fields = try container(keyedBy: StringCodingKey.self)
        let unknown = fields.allKeys.first { Key(stringValue: $0.stringValue) == nil }
        try unknown.map { DecodingError.dataCorruptedError(forKey: $0, in: fields, debugDescription: "Unsupported field '\($0)'") }?.raise()
    }
}

extension KeyedDecodingContainer {
    public func decode<Value: Decodable>(forKey key: Key, as type: Value.Type = Value.self) throws(any Error) -> Value { try decode(type, forKey: key) }
    public func decode<Value: Decodable>(forKey key: Key, as _: Value?.Type = Value?.self) throws(any Error) -> Value? { try decodeIfPresent(Value.self, forKey: key) }

    public func decode<Value: Decodable>(forKey key: Key, as type: Value.Type = Value.self, default value: @autoclosure () -> Value) throws(any Error) -> Value {
        contains(key) ? try decode(type, forKey: key) : value()
    }
}

extension SingleValueDecodingContainer {
    public func decodeIfMatching<Value: Decodable>(_ type: Value.Type) throws(any Error) -> Value? {
        func matches(_ context: DecodingError.Context) -> Bool { context.codingPath.elementsEqual(codingPath, by: sameKey) }
        do { return try decode(type) } catch DecodingError.typeMismatch(_, let context) where matches(context), DecodingError.valueNotFound(_, let context) where matches(context) { return nil }
    }
}

func sameKey(_ left: any CodingKey, _ right: any CodingKey) -> Bool { left.stringValue == right.stringValue && left.intValue == right.intValue }

extension KeyedEncodingContainer {
    public mutating func encode<Element: CaseIterable & Encodable & Hashable>(_ elements: Set<Element>, forKey key: Key) throws(any Error) {
        try encode(Element.allCases.filter(elements.contains), forKey: key)
    }
}
