import Foundation

// --- [MODELS] --------------------------------------------------------------------------

package struct FiniteFloatEncoder<Value: Encodable>: Encodable {
    let value: Value

    package init(_ value: Value) { self.value = value }

    package func encode(to encoder: any Encoder) throws {
        switch value {
            case let number as Double:
                var container = encoder.singleValueContainer()
                try container.encode(number.isFinite ? number : 0)
            case let number as Float:
                var container = encoder.singleValueContainer()
                try container.encode(number.isFinite ? number : 0)
            case is Date, is Data, is URL, is Decimal:
                var container = encoder.singleValueContainer()
                try container.encode(value)
            default:
                try value.encode(to: ProxyEncoder(encoder))
        }
    }
}

private struct ProxyEncoder: Encoder {
    let base: any Encoder

    init(_ base: any Encoder) { self.base = base }

    var codingPath: [any CodingKey] { base.codingPath }
    var userInfo: [CodingUserInfoKey: Any] { base.userInfo }

    func container<Key: CodingKey>(keyedBy type: Key.Type) -> KeyedEncodingContainer<Key> {
        KeyedEncodingContainer(KeyedContainer(base.container(keyedBy: type)))
    }

    func unkeyedContainer() -> any UnkeyedEncodingContainer {
        UnkeyedContainer(base.unkeyedContainer())
    }

    func singleValueContainer() -> any SingleValueEncodingContainer {
        SingleContainer(base.singleValueContainer())
    }
}

private struct KeyedContainer<Key: CodingKey>: KeyedEncodingContainerProtocol {
    var base: KeyedEncodingContainer<Key>

    init(_ base: KeyedEncodingContainer<Key>) { self.base = base }

    var codingPath: [any CodingKey] { base.codingPath }

    mutating func encodeNil(forKey key: Key) throws { try base.encodeNil(forKey: key) }
    mutating func encode(_ value: Bool, forKey key: Key) throws { try base.encode(value, forKey: key) }
    mutating func encode(_ value: String, forKey key: Key) throws { try base.encode(value, forKey: key) }
    mutating func encode(_ value: Double, forKey key: Key) throws { try base.encode(value.isFinite ? value : 0, forKey: key) }
    mutating func encode(_ value: Float, forKey key: Key) throws { try base.encode(value.isFinite ? value : 0, forKey: key) }
    mutating func encode(_ value: Int, forKey key: Key) throws { try base.encode(value, forKey: key) }
    mutating func encode(_ value: Int8, forKey key: Key) throws { try base.encode(value, forKey: key) }
    mutating func encode(_ value: Int16, forKey key: Key) throws { try base.encode(value, forKey: key) }
    mutating func encode(_ value: Int32, forKey key: Key) throws { try base.encode(value, forKey: key) }
    mutating func encode(_ value: Int64, forKey key: Key) throws { try base.encode(value, forKey: key) }
    mutating func encode(_ value: UInt, forKey key: Key) throws { try base.encode(value, forKey: key) }
    mutating func encode(_ value: UInt8, forKey key: Key) throws { try base.encode(value, forKey: key) }
    mutating func encode(_ value: UInt16, forKey key: Key) throws { try base.encode(value, forKey: key) }
    mutating func encode(_ value: UInt32, forKey key: Key) throws { try base.encode(value, forKey: key) }
    mutating func encode(_ value: UInt64, forKey key: Key) throws { try base.encode(value, forKey: key) }

    mutating func encode<T: Encodable>(_ value: T, forKey key: Key) throws {
        if value is Date || value is Data || value is URL || value is Decimal {
            try base.encode(value, forKey: key)
        } else {
            try base.encode(FiniteFloatEncoder(value), forKey: key)
        }
    }

    mutating func nestedContainer<NestedKey: CodingKey>(keyedBy keyType: NestedKey.Type, forKey key: Key) -> KeyedEncodingContainer<NestedKey> {
        KeyedEncodingContainer(KeyedContainer<NestedKey>(base.nestedContainer(keyedBy: keyType, forKey: key)))
    }

    mutating func nestedUnkeyedContainer(forKey key: Key) -> any UnkeyedEncodingContainer {
        UnkeyedContainer(base.nestedUnkeyedContainer(forKey: key))
    }

    mutating func superEncoder() -> any Encoder { ProxyEncoder(base.superEncoder()) }
    mutating func superEncoder(forKey key: Key) -> any Encoder { ProxyEncoder(base.superEncoder(forKey: key)) }
}

private struct UnkeyedContainer: UnkeyedEncodingContainer {
    var base: any UnkeyedEncodingContainer

    init(_ base: any UnkeyedEncodingContainer) { self.base = base }

    var codingPath: [any CodingKey] { base.codingPath }
    var count: Int { base.count }

    mutating func encodeNil() throws { try base.encodeNil() }
    mutating func encode(_ value: Bool) throws { try base.encode(value) }
    mutating func encode(_ value: String) throws { try base.encode(value) }
    mutating func encode(_ value: Double) throws { try base.encode(value.isFinite ? value : 0) }
    mutating func encode(_ value: Float) throws { try base.encode(value.isFinite ? value : 0) }
    mutating func encode(_ value: Int) throws { try base.encode(value) }
    mutating func encode(_ value: Int8) throws { try base.encode(value) }
    mutating func encode(_ value: Int16) throws { try base.encode(value) }
    mutating func encode(_ value: Int32) throws { try base.encode(value) }
    mutating func encode(_ value: Int64) throws { try base.encode(value) }
    mutating func encode(_ value: UInt) throws { try base.encode(value) }
    mutating func encode(_ value: UInt8) throws { try base.encode(value) }
    mutating func encode(_ value: UInt16) throws { try base.encode(value) }
    mutating func encode(_ value: UInt32) throws { try base.encode(value) }
    mutating func encode(_ value: UInt64) throws { try base.encode(value) }

    mutating func encode<T: Encodable>(_ value: T) throws {
        if value is Date || value is Data || value is URL || value is Decimal {
            try base.encode(value)
        } else {
            try base.encode(FiniteFloatEncoder(value))
        }
    }

    mutating func nestedContainer<NestedKey: CodingKey>(keyedBy keyType: NestedKey.Type) -> KeyedEncodingContainer<NestedKey> {
        KeyedEncodingContainer(KeyedContainer<NestedKey>(base.nestedContainer(keyedBy: keyType)))
    }

    mutating func nestedUnkeyedContainer() -> any UnkeyedEncodingContainer {
        Self(base.nestedUnkeyedContainer())
    }

    mutating func superEncoder() -> any Encoder { ProxyEncoder(base.superEncoder()) }
}

private struct SingleContainer: SingleValueEncodingContainer {
    var base: any SingleValueEncodingContainer

    init(_ base: any SingleValueEncodingContainer) { self.base = base }

    var codingPath: [any CodingKey] { base.codingPath }

    mutating func encodeNil() throws { try base.encodeNil() }
    mutating func encode(_ value: Bool) throws { try base.encode(value) }
    mutating func encode(_ value: String) throws { try base.encode(value) }
    mutating func encode(_ value: Double) throws { try base.encode(value.isFinite ? value : 0) }
    mutating func encode(_ value: Float) throws { try base.encode(value.isFinite ? value : 0) }
    mutating func encode(_ value: Int) throws { try base.encode(value) }
    mutating func encode(_ value: Int8) throws { try base.encode(value) }
    mutating func encode(_ value: Int16) throws { try base.encode(value) }
    mutating func encode(_ value: Int32) throws { try base.encode(value) }
    mutating func encode(_ value: Int64) throws { try base.encode(value) }
    mutating func encode(_ value: UInt) throws { try base.encode(value) }
    mutating func encode(_ value: UInt8) throws { try base.encode(value) }
    mutating func encode(_ value: UInt16) throws { try base.encode(value) }
    mutating func encode(_ value: UInt32) throws { try base.encode(value) }
    mutating func encode(_ value: UInt64) throws { try base.encode(value) }

    mutating func encode<T: Encodable>(_ value: T) throws {
        if value is Date || value is Data || value is URL || value is Decimal {
            try base.encode(value)
        } else {
            try base.encode(FiniteFloatEncoder(value))
        }
    }
}
