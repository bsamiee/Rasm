import Foundation

// --- [MODELS] --------------------------------------------------------------------------

public struct FiniteFloatEncoder<Value: Encodable>: Encodable {
    public let value: Value

    public init(_ value: Value) { self.value = value }

    public func encode(to encoder: any Encoder) throws {
        switch value {
            case let number as Double:
                var container = encoder.singleValueContainer()
                try container.encode(sanitized(number))
            case let number as Float:
                var container = encoder.singleValueContainer()
                try container.encode(sanitized(number))
            case _ where isDirectValue(value):
                var container = encoder.singleValueContainer()
                try container.encode(value)
            default:
                try value.encode(to: FiniteEncoder(base: encoder))
        }
    }
}

extension FiniteFloatEncoder: Sendable where Value: Sendable {}

private struct FiniteEncoder: Encoder {
    let base: any Encoder

    var codingPath: [any CodingKey] { base.codingPath }
    var userInfo: [CodingUserInfoKey: Any] { base.userInfo }

    func container<Key: CodingKey>(keyedBy type: Key.Type) -> KeyedEncodingContainer<Key> {
        KeyedEncodingContainer(FiniteKeyedContainer(base: base.container(keyedBy: type)))
    }

    func unkeyedContainer() -> any UnkeyedEncodingContainer {
        FiniteUnkeyedContainer(base: base.unkeyedContainer())
    }

    func singleValueContainer() -> any SingleValueEncodingContainer {
        FiniteSingleContainer(base: base.singleValueContainer())
    }
}

private struct FiniteKeyedContainer<Key: CodingKey>: KeyedEncodingContainerProtocol {
    var base: KeyedEncodingContainer<Key>

    var codingPath: [any CodingKey] { base.codingPath }

    mutating func encodeNil(forKey key: Key) throws { try base.encodeNil(forKey: key) }
    mutating func encode(_ value: Bool, forKey key: Key) throws { try base.encode(value, forKey: key) }
    mutating func encode(_ value: String, forKey key: Key) throws { try base.encode(value, forKey: key) }
    mutating func encode(_ value: Double, forKey key: Key) throws { try base.encode(sanitized(value), forKey: key) }
    mutating func encode(_ value: Float, forKey key: Key) throws { try base.encode(sanitized(value), forKey: key) }
    mutating func encode(_ value: Int, forKey key: Key) throws { try base.encode(value, forKey: key) }
    mutating func encode(_ value: Int8, forKey key: Key) throws { try base.encode(value, forKey: key) }
    mutating func encode(_ value: Int16, forKey key: Key) throws { try base.encode(value, forKey: key) }
    mutating func encode(_ value: Int32, forKey key: Key) throws { try base.encode(value, forKey: key) }
    mutating func encode(_ value: Int64, forKey key: Key) throws { try base.encode(value, forKey: key) }
    mutating func encode(_ value: Int128, forKey key: Key) throws { try base.encode(value, forKey: key) }
    mutating func encode(_ value: UInt, forKey key: Key) throws { try base.encode(value, forKey: key) }
    mutating func encode(_ value: UInt8, forKey key: Key) throws { try base.encode(value, forKey: key) }
    mutating func encode(_ value: UInt16, forKey key: Key) throws { try base.encode(value, forKey: key) }
    mutating func encode(_ value: UInt32, forKey key: Key) throws { try base.encode(value, forKey: key) }
    mutating func encode(_ value: UInt64, forKey key: Key) throws { try base.encode(value, forKey: key) }
    mutating func encode(_ value: UInt128, forKey key: Key) throws { try base.encode(value, forKey: key) }

    mutating func encode<T: Encodable>(_ value: T, forKey key: Key) throws {
        if isDirectValue(value) {
            try base.encode(value, forKey: key)
        } else {
            try base.encode(FiniteFloatEncoder(value), forKey: key)
        }
    }

    mutating func nestedContainer<NestedKey: CodingKey>(keyedBy keyType: NestedKey.Type, forKey key: Key) -> KeyedEncodingContainer<NestedKey> {
        KeyedEncodingContainer(FiniteKeyedContainer<NestedKey>(base: base.nestedContainer(keyedBy: keyType, forKey: key)))
    }

    mutating func nestedUnkeyedContainer(forKey key: Key) -> any UnkeyedEncodingContainer {
        FiniteUnkeyedContainer(base: base.nestedUnkeyedContainer(forKey: key))
    }

    mutating func superEncoder() -> any Encoder { FiniteEncoder(base: base.superEncoder()) }
    mutating func superEncoder(forKey key: Key) -> any Encoder { FiniteEncoder(base: base.superEncoder(forKey: key)) }
}

private protocol FiniteScalarContainer {
    mutating func writeNil() throws
    mutating func writeDirect<T: Encodable>(_ value: T) throws
}

extension FiniteScalarContainer {
    mutating func encodeNil() throws { try writeNil() }
    mutating func encode(_ value: Bool) throws { try writeDirect(value) }
    mutating func encode(_ value: String) throws { try writeDirect(value) }
    mutating func encode(_ value: Double) throws { try writeDirect(sanitized(value)) }
    mutating func encode(_ value: Float) throws { try writeDirect(sanitized(value)) }
    mutating func encode(_ value: Int) throws { try writeDirect(value) }
    mutating func encode(_ value: Int8) throws { try writeDirect(value) }
    mutating func encode(_ value: Int16) throws { try writeDirect(value) }
    mutating func encode(_ value: Int32) throws { try writeDirect(value) }
    mutating func encode(_ value: Int64) throws { try writeDirect(value) }
    mutating func encode(_ value: UInt) throws { try writeDirect(value) }
    mutating func encode(_ value: UInt8) throws { try writeDirect(value) }
    mutating func encode(_ value: UInt16) throws { try writeDirect(value) }
    mutating func encode(_ value: UInt32) throws { try writeDirect(value) }
    mutating func encode(_ value: UInt64) throws { try writeDirect(value) }

    mutating func encode<T: Encodable>(_ value: T) throws {
        if isDirectValue(value) {
            try writeDirect(value)
        } else {
            try writeDirect(FiniteFloatEncoder(value))
        }
    }
}

private struct FiniteUnkeyedContainer: UnkeyedEncodingContainer, FiniteScalarContainer {
    var base: any UnkeyedEncodingContainer

    var codingPath: [any CodingKey] { base.codingPath }
    var count: Int { base.count }

    mutating func writeNil() throws { try base.encodeNil() }
    mutating func writeDirect<T: Encodable>(_ value: T) throws { try base.encode(value) }

    mutating func nestedContainer<NestedKey: CodingKey>(keyedBy keyType: NestedKey.Type) -> KeyedEncodingContainer<NestedKey> {
        KeyedEncodingContainer(FiniteKeyedContainer<NestedKey>(base: base.nestedContainer(keyedBy: keyType)))
    }

    mutating func nestedUnkeyedContainer() -> any UnkeyedEncodingContainer {
        Self(base: base.nestedUnkeyedContainer())
    }

    mutating func superEncoder() -> any Encoder { FiniteEncoder(base: base.superEncoder()) }
}

private struct FiniteSingleContainer: SingleValueEncodingContainer, FiniteScalarContainer {
    var base: any SingleValueEncodingContainer

    var codingPath: [any CodingKey] { base.codingPath }

    mutating func writeNil() throws { try base.encodeNil() }
    mutating func writeDirect<T: Encodable>(_ value: T) throws { try base.encode(value) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

private func sanitized<Value: FloatingPoint>(_ value: Value) -> Value {
    value.isFinite ? value : 0
}

private func isDirectValue<Value>(_ value: Value) -> Bool {
    value is Date || value is Data || value is URL || value is Decimal || value is Int128 || value is UInt128
}
