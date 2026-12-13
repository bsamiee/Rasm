internal import Foundation

// --- [MODELS] --------------------------------------------------------------------------

public struct FiniteFloatEncoder<Value: Encodable>: Encodable {
    public let value: Value

    public init(_ value: Value) { self.value = value }

    public func encode(to encoder: any Encoder) throws(EncodingError) {
        try EncodingError.converting(value, at: encoder.codingPath) {
            switch nativeEncoding(of: value) {
            case let native?:
                var container = encoder.singleValueContainer()
                try container.encode(native)
            case nil: try value.encode(to: FiniteEncoder(base: encoder))
            }
        }
    }
}

extension FiniteFloatEncoder: Sendable where Value: Sendable {}

private protocol FiniteFloatRepresentation { var finiteFloatRepresentation: any Encodable { get } }

extension FiniteFloatRepresentation where Self: BinaryFloatingPoint & Encodable { fileprivate var finiteFloatRepresentation: any Encodable { sanitized(self) } }

extension Double: FiniteFloatRepresentation {}
extension Float: FiniteFloatRepresentation {}

extension Dictionary: FiniteFloatRepresentation where Key == String, Value: Encodable { fileprivate var finiteFloatRepresentation: any Encodable { mapValues(FiniteFloatEncoder.init) } }

private struct FinitePayload<Value: Encodable>: Encodable {
    let value: Value

    static func wrapping(_ value: Value) -> any Encodable { nativeEncoding(of: value) ?? Self(value: value) }

    func encode(to encoder: any Encoder) throws(EncodingError) { try EncodingError.converting(value, at: encoder.codingPath) { try value.encode(to: FiniteEncoder(base: encoder)) } }
}

private struct FiniteEncoder: Encoder {
    let base: any Encoder

    var codingPath: [any CodingKey] { base.codingPath }
    var userInfo: [CodingUserInfoKey: Any] { base.userInfo }

    func container<Key: CodingKey>(keyedBy type: Key.Type) -> KeyedEncodingContainer<Key> { KeyedEncodingContainer(FiniteKeyedContainer(base: base.container(keyedBy: type))) }

    func unkeyedContainer() -> any UnkeyedEncodingContainer { FiniteUnkeyedContainer(base: base.unkeyedContainer()) }

    func singleValueContainer() -> any SingleValueEncodingContainer { FiniteSingleContainer(base: base.singleValueContainer()) }
}

private struct FiniteKeyedContainer<Key: CodingKey>: KeyedEncodingContainerProtocol {
    var base: KeyedEncodingContainer<Key>

    var codingPath: [any CodingKey] { base.codingPath }
    mutating func encodeNil(forKey key: Key) throws(EncodingError) { try EncodingError.converting(Optional<Never>.none as Any, at: codingPath + [key]) { try base.encodeNil(forKey: key) } }

    mutating func encode(_ value: Double, forKey key: Key) throws(EncodingError) { try EncodingError.converting(value, at: codingPath + [key]) { try base.encode(sanitized(value), forKey: key) } }
    mutating func encode(_ value: Float, forKey key: Key) throws(EncodingError) { try EncodingError.converting(value, at: codingPath + [key]) { try base.encode(sanitized(value), forKey: key) } }
    mutating func encode(_ value: Int128, forKey key: Key) throws(EncodingError) { try EncodingError.converting(value, at: codingPath + [key]) { try base.encode(value, forKey: key) } }
    mutating func encode(_ value: UInt128, forKey key: Key) throws(EncodingError) { try EncodingError.converting(value, at: codingPath + [key]) { try base.encode(value, forKey: key) } }

    mutating func encode<T: Encodable>(_ value: T, forKey key: Key) throws(EncodingError) {
        try EncodingError.converting(value, at: codingPath + [key]) { try base.encode(FinitePayload.wrapping(value), forKey: key) }
    }

    mutating func nestedContainer<NestedKey: CodingKey>(keyedBy keyType: NestedKey.Type, forKey key: Key) -> KeyedEncodingContainer<NestedKey> {
        KeyedEncodingContainer(FiniteKeyedContainer<NestedKey>(base: base.nestedContainer(keyedBy: keyType, forKey: key)))
    }

    mutating func nestedUnkeyedContainer(forKey key: Key) -> any UnkeyedEncodingContainer { FiniteUnkeyedContainer(base: base.nestedUnkeyedContainer(forKey: key)) }

    mutating func superEncoder() -> any Encoder { FiniteEncoder(base: base.superEncoder()) }
    mutating func superEncoder(forKey key: Key) -> any Encoder { FiniteEncoder(base: base.superEncoder(forKey: key)) }
}

private struct FiniteUnkeyedContainer: UnkeyedEncodingContainer {
    var base: any UnkeyedEncodingContainer

    var codingPath: [any CodingKey] { base.codingPath }
    var count: Int { base.count }

    mutating func encodeNil() throws(EncodingError) { try EncodingError.converting(Optional<Never>.none as Any, at: codingPath) { try base.encodeNil() } }
    mutating func encode(_ value: Double) throws(EncodingError) { try EncodingError.converting(value, at: codingPath) { try base.encode(sanitized(value)) } }
    mutating func encode(_ value: Float) throws(EncodingError) { try EncodingError.converting(value, at: codingPath) { try base.encode(sanitized(value)) } }
    mutating func encode(_ value: Int128) throws(EncodingError) { try EncodingError.converting(value, at: codingPath) { try base.encode(value) } }
    mutating func encode(_ value: UInt128) throws(EncodingError) { try EncodingError.converting(value, at: codingPath) { try base.encode(value) } }

    mutating func encode<T: Encodable>(_ value: T) throws(EncodingError) { try EncodingError.converting(value, at: codingPath) { try base.encode(FinitePayload.wrapping(value)) } }

    mutating func nestedContainer<NestedKey: CodingKey>(keyedBy keyType: NestedKey.Type) -> KeyedEncodingContainer<NestedKey> {
        KeyedEncodingContainer(FiniteKeyedContainer<NestedKey>(base: base.nestedContainer(keyedBy: keyType)))
    }

    mutating func nestedUnkeyedContainer() -> any UnkeyedEncodingContainer { Self(base: base.nestedUnkeyedContainer()) }

    mutating func superEncoder() -> any Encoder { FiniteEncoder(base: base.superEncoder()) }
}

private struct FiniteSingleContainer: SingleValueEncodingContainer {
    var base: any SingleValueEncodingContainer

    var codingPath: [any CodingKey] { base.codingPath }

    mutating func encodeNil() throws(EncodingError) { try EncodingError.converting(Optional<Never>.none as Any, at: codingPath) { try base.encodeNil() } }
    mutating func encode(_ value: Double) throws(EncodingError) { try EncodingError.converting(value, at: codingPath) { try base.encode(sanitized(value)) } }
    mutating func encode(_ value: Float) throws(EncodingError) { try EncodingError.converting(value, at: codingPath) { try base.encode(sanitized(value)) } }
    mutating func encode(_ value: Int128) throws(EncodingError) { try EncodingError.converting(value, at: codingPath) { try base.encode(value) } }
    mutating func encode(_ value: UInt128) throws(EncodingError) { try EncodingError.converting(value, at: codingPath) { try base.encode(value) } }

    mutating func encode<T: Encodable>(_ value: T) throws(EncodingError) { try EncodingError.converting(value, at: codingPath) { try base.encode(FinitePayload.wrapping(value)) } }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

private func sanitized<Value: FloatingPoint>(_ value: Value) -> Value { value.isFinite ? value : 0 }

private func nativeEncoding<Value: Encodable>(of value: Value) -> (any Encodable)? {
    switch Value.self {
    case is Date.Type, is Data.Type, is URL.Type, is Decimal.Type, is Bool.Type, is String.Type, is Int.Type, is Int8.Type, is Int16.Type, is Int32.Type, is Int64.Type, is Int128.Type, is UInt.Type,
        is UInt8.Type, is UInt16.Type, is UInt32.Type, is UInt64.Type, is UInt128.Type:
        value
    default: (value as? any FiniteFloatRepresentation)?.finiteFloatRepresentation
    }
}
