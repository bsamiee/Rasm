public import Foundation

// --- [TYPES] ---------------------------------------------------------------------------

@attached(extension, conformances: Codable, names: named(CodingKeys), named(encode(to:)), named(init(from:))) public macro DefaultedCodable() =
    #externalMacro(module: "EncodingMacros", type: "DefaultedCodableMacro")

@propertyWrapper public struct Lossy<Value: Decodable>: Decodable {
    public var wrappedValue: Value?

    public init(wrappedValue: Value?) { self.wrappedValue = wrappedValue }
    public init(from decoder: any Decoder) throws(any Error) {
        do { try self.init(wrappedValue: decoder.singleValueContainer().decode(Value.self)) } catch is DecodingError { self.init(wrappedValue: nil) }
    }
}

extension Lossy: Sendable where Value: Sendable {}
extension Lossy: Equatable where Value: Equatable {}
extension Lossy: Hashable where Value: Hashable {}
extension Lossy: Encodable where Value: Encodable { public func encode(to encoder: any Encoder) throws(any Error) { try wrappedValue.encode(to: encoder) } }

private struct Decoded<Value>: DecodableWithConfiguration {
    let value: Value

    init(from decoder: any Decoder, configuration read: @escaping (any Decoder) throws(any Error) -> Value) throws(any Error) { value = try read(decoder) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension JSONDecoder {
    public func decode<Value>(from data: Data, using read: @escaping (any Decoder) throws(any Error) -> Value) throws(any Error) -> Value {
        try decode(Decoded<Value>.self, from: data, configuration: read).value
    }
}

extension PropertyListDecoder {
    public func decode<Value>(from data: Data, using read: @escaping (any Decoder) throws(any Error) -> Value) throws(any Error) -> Value {
        try decode(Decoded<Value>.self, from: data, configuration: read).value
    }
}

package func decodedProperty<Value>(_ value: Any, as type: Value.Type = Value.self, allowingFloatingPointIntegers: Bool = true) -> Value? {
    func integer<Word: FixedWidthInteger>(_ type: Word.Type) -> Value? {
        switch value {
        case let word as any BinaryInteger: Word(exactly: word) as? Value
        case let number as NSNumber:
            switch (JSONValue(number), allowingFloatingPointIntegers) {
            case (.number, false), (.decimal, false): nil
            case (let value, _): value.whole(as: type) as? Value
            }
        default: nil
        }
    }
    func floating<Real: BinaryFloatingPoint>(_: Real.Type) -> Value? {
        let result: Real? =
            switch value {
            case let word as any BinaryInteger: Real(exactly: word)
            case let real as any BinaryFloatingPoint: Real(exactly: real)
            case let number as NSNumber: Real(exactly: JSONValue(number))
            default: nil
            }
        return result.flatMap { $0.isFinite ? $0 as? Value : nil }
    }
    func numeric<Number: Numeric>(_ type: Number.Type) -> Value? {
        switch value {
        case let decimal as Decimal where type == Decimal.self: decimal.isFinite ? decimal as? Value : nil
        case let word as any BinaryInteger: Number(exactly: word) as? Value
        case let real as any FloatingPoint where type is any FloatingPoint.Type: real.isFinite ? real as? Value : nil
        case _ where type is any BinaryInteger.Type || type is any FloatingPoint.Type: nil
        default: value as? Value
        }
    }
    return switch type {
    case is Bool.Type: (value as? NSNumber).flatMap { CFGetTypeID($0) == CFBooleanGetTypeID() ? $0.boolValue as? Value : nil }
    case let target as any FixedWidthInteger.Type: integer(target)
    case let target as any BinaryFloatingPoint.Type: floating(target)
    case let target as any Numeric.Type: numeric(target)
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
    public func decode<Value>(_ type: Lossy<Value>.Type, forKey key: Key) throws(any Error) -> Lossy<Value> { try decodeIfPresent(type, forKey: key) ?? Lossy(wrappedValue: nil) }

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

extension Set where Element: CaseIterable { fileprivate var inCaseOrder: [Element] { Element.allCases.filter(contains) } }

extension KeyedEncodingContainer {
    public mutating func encode(_ set: Set<some Comparable & Encodable>, forKey key: Key) throws(any Error) { try encode(set.sorted(), forKey: key) }
    public mutating func encode(_ set: Set<some CaseIterable & Encodable>, forKey key: Key) throws(any Error) { try encode(set.inCaseOrder, forKey: key) }
    public mutating func encode(_ set: Set<some CaseIterable & Comparable & Encodable>, forKey key: Key) throws(any Error) { try encode(set.inCaseOrder, forKey: key) }

    public mutating func encode(_ set: Set<some Comparable & Encodable>?, forKey key: Key) throws(any Error) { try encode(set?.sorted(), forKey: key) }
    public mutating func encode(_ set: Set<some CaseIterable & Encodable>?, forKey key: Key) throws(any Error) { try encode(set?.inCaseOrder, forKey: key) }
    public mutating func encode(_ set: Set<some CaseIterable & Comparable & Encodable>?, forKey key: Key) throws(any Error) { try encode(set?.inCaseOrder, forKey: key) }

    public mutating func encodeIfPresent(_ set: Set<some Comparable & Encodable>?, forKey key: Key) throws(any Error) { try encodeIfPresent(set?.sorted(), forKey: key) }
    public mutating func encodeIfPresent(_ set: Set<some CaseIterable & Encodable>?, forKey key: Key) throws(any Error) { try encodeIfPresent(set?.inCaseOrder, forKey: key) }
    public mutating func encodeIfPresent(_ set: Set<some CaseIterable & Comparable & Encodable>?, forKey key: Key) throws(any Error) { try encodeIfPresent(set?.inCaseOrder, forKey: key) }
}
