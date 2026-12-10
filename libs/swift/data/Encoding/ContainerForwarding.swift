// --- [TYPES] ---------------------------------------------------------------------------

package protocol KeyedEncodingProxy: KeyedEncodingContainerProtocol {
    var base: KeyedEncodingContainer<Key> { get set }
    func prepareKey(_ key: Key) throws -> Key
}

package extension KeyedEncodingProxy {
    var codingPath: [any CodingKey] { base.codingPath }

    func prepareKey(_ key: Key) throws -> Key { key }

    mutating func encodeNil(forKey key: Key) throws { try base.encodeNil(forKey: prepareKey(key)) }
    mutating func encode(_ value: Bool, forKey key: Key) throws { try base.encode(value, forKey: prepareKey(key)) }
    mutating func encode(_ value: String, forKey key: Key) throws { try base.encode(value, forKey: prepareKey(key)) }
    mutating func encode(_ value: Double, forKey key: Key) throws { try base.encode(value, forKey: prepareKey(key)) }
    mutating func encode(_ value: Float, forKey key: Key) throws { try base.encode(value, forKey: prepareKey(key)) }
    mutating func encode(_ value: Int, forKey key: Key) throws { try base.encode(value, forKey: prepareKey(key)) }
    mutating func encode(_ value: Int8, forKey key: Key) throws { try base.encode(value, forKey: prepareKey(key)) }
    mutating func encode(_ value: Int16, forKey key: Key) throws { try base.encode(value, forKey: prepareKey(key)) }
    mutating func encode(_ value: Int32, forKey key: Key) throws { try base.encode(value, forKey: prepareKey(key)) }
    mutating func encode(_ value: Int64, forKey key: Key) throws { try base.encode(value, forKey: prepareKey(key)) }
    mutating func encode(_ value: Int128, forKey key: Key) throws { try base.encode(value, forKey: prepareKey(key)) }
    mutating func encode(_ value: UInt, forKey key: Key) throws { try base.encode(value, forKey: prepareKey(key)) }
    mutating func encode(_ value: UInt8, forKey key: Key) throws { try base.encode(value, forKey: prepareKey(key)) }
    mutating func encode(_ value: UInt16, forKey key: Key) throws { try base.encode(value, forKey: prepareKey(key)) }
    mutating func encode(_ value: UInt32, forKey key: Key) throws { try base.encode(value, forKey: prepareKey(key)) }
    mutating func encode(_ value: UInt64, forKey key: Key) throws { try base.encode(value, forKey: prepareKey(key)) }
    mutating func encode(_ value: UInt128, forKey key: Key) throws { try base.encode(value, forKey: prepareKey(key)) }
    mutating func encode<T: Encodable>(_ value: T, forKey key: Key) throws { try base.encode(value, forKey: prepareKey(key)) }

    mutating func superEncoder() -> any Encoder { base.superEncoder() }
}

package protocol KeyedDecodingProxy: KeyedDecodingContainerProtocol {
    associatedtype BaseKey: CodingKey = Key
    var base: KeyedDecodingContainer<BaseKey> { get }
    func prepareKey(_ key: Key) throws -> BaseKey
    func prepareOptionalKey(_ key: Key) throws -> BaseKey?
}

package extension KeyedDecodingProxy {
    var codingPath: [any CodingKey] { base.codingPath }

    func prepareOptionalKey(_ key: Key) throws -> BaseKey? {
        contains(key) ? try prepareKey(key) : nil
    }

    func decodeNil(forKey key: Key) throws -> Bool { try base.decodeNil(forKey: prepareKey(key)) }
    func decode(_ type: Bool.Type, forKey key: Key) throws -> Bool { try base.decode(type, forKey: prepareKey(key)) }
    func decode(_ type: String.Type, forKey key: Key) throws -> String { try base.decode(type, forKey: prepareKey(key)) }
    func decode(_ type: Double.Type, forKey key: Key) throws -> Double { try base.decode(type, forKey: prepareKey(key)) }
    func decode(_ type: Float.Type, forKey key: Key) throws -> Float { try base.decode(type, forKey: prepareKey(key)) }
    func decode(_ type: Int.Type, forKey key: Key) throws -> Int { try base.decode(type, forKey: prepareKey(key)) }
    func decode(_ type: Int8.Type, forKey key: Key) throws -> Int8 { try base.decode(type, forKey: prepareKey(key)) }
    func decode(_ type: Int16.Type, forKey key: Key) throws -> Int16 { try base.decode(type, forKey: prepareKey(key)) }
    func decode(_ type: Int32.Type, forKey key: Key) throws -> Int32 { try base.decode(type, forKey: prepareKey(key)) }
    func decode(_ type: Int64.Type, forKey key: Key) throws -> Int64 { try base.decode(type, forKey: prepareKey(key)) }
    func decode(_ type: Int128.Type, forKey key: Key) throws -> Int128 { try base.decode(type, forKey: prepareKey(key)) }
    func decode(_ type: UInt.Type, forKey key: Key) throws -> UInt { try base.decode(type, forKey: prepareKey(key)) }
    func decode(_ type: UInt8.Type, forKey key: Key) throws -> UInt8 { try base.decode(type, forKey: prepareKey(key)) }
    func decode(_ type: UInt16.Type, forKey key: Key) throws -> UInt16 { try base.decode(type, forKey: prepareKey(key)) }
    func decode(_ type: UInt32.Type, forKey key: Key) throws -> UInt32 { try base.decode(type, forKey: prepareKey(key)) }
    func decode(_ type: UInt64.Type, forKey key: Key) throws -> UInt64 { try base.decode(type, forKey: prepareKey(key)) }
    func decode(_ type: UInt128.Type, forKey key: Key) throws -> UInt128 { try base.decode(type, forKey: prepareKey(key)) }
    func decode<T: Decodable>(_ type: T.Type, forKey key: Key) throws -> T { try base.decode(type, forKey: prepareKey(key)) }

    func decodeIfPresent(_ type: Bool.Type, forKey key: Key) throws -> Bool? { try prepareOptionalKey(key).flatMap { try base.decodeIfPresent(type, forKey: $0) } }
    func decodeIfPresent(_ type: String.Type, forKey key: Key) throws -> String? { try prepareOptionalKey(key).flatMap { try base.decodeIfPresent(type, forKey: $0) } }
    func decodeIfPresent(_ type: Double.Type, forKey key: Key) throws -> Double? { try prepareOptionalKey(key).flatMap { try base.decodeIfPresent(type, forKey: $0) } }
    func decodeIfPresent(_ type: Float.Type, forKey key: Key) throws -> Float? { try prepareOptionalKey(key).flatMap { try base.decodeIfPresent(type, forKey: $0) } }
    func decodeIfPresent(_ type: Int.Type, forKey key: Key) throws -> Int? { try prepareOptionalKey(key).flatMap { try base.decodeIfPresent(type, forKey: $0) } }
    func decodeIfPresent(_ type: Int8.Type, forKey key: Key) throws -> Int8? { try prepareOptionalKey(key).flatMap { try base.decodeIfPresent(type, forKey: $0) } }
    func decodeIfPresent(_ type: Int16.Type, forKey key: Key) throws -> Int16? { try prepareOptionalKey(key).flatMap { try base.decodeIfPresent(type, forKey: $0) } }
    func decodeIfPresent(_ type: Int32.Type, forKey key: Key) throws -> Int32? { try prepareOptionalKey(key).flatMap { try base.decodeIfPresent(type, forKey: $0) } }
    func decodeIfPresent(_ type: Int64.Type, forKey key: Key) throws -> Int64? { try prepareOptionalKey(key).flatMap { try base.decodeIfPresent(type, forKey: $0) } }
    func decodeIfPresent(_ type: Int128.Type, forKey key: Key) throws -> Int128? { try prepareOptionalKey(key).flatMap { try base.decodeIfPresent(type, forKey: $0) } }
    func decodeIfPresent(_ type: UInt.Type, forKey key: Key) throws -> UInt? { try prepareOptionalKey(key).flatMap { try base.decodeIfPresent(type, forKey: $0) } }
    func decodeIfPresent(_ type: UInt8.Type, forKey key: Key) throws -> UInt8? { try prepareOptionalKey(key).flatMap { try base.decodeIfPresent(type, forKey: $0) } }
    func decodeIfPresent(_ type: UInt16.Type, forKey key: Key) throws -> UInt16? { try prepareOptionalKey(key).flatMap { try base.decodeIfPresent(type, forKey: $0) } }
    func decodeIfPresent(_ type: UInt32.Type, forKey key: Key) throws -> UInt32? { try prepareOptionalKey(key).flatMap { try base.decodeIfPresent(type, forKey: $0) } }
    func decodeIfPresent(_ type: UInt64.Type, forKey key: Key) throws -> UInt64? { try prepareOptionalKey(key).flatMap { try base.decodeIfPresent(type, forKey: $0) } }
    func decodeIfPresent(_ type: UInt128.Type, forKey key: Key) throws -> UInt128? { try prepareOptionalKey(key).flatMap { try base.decodeIfPresent(type, forKey: $0) } }
    func decodeIfPresent<T: Decodable>(_ type: T.Type, forKey key: Key) throws -> T? { try prepareOptionalKey(key).flatMap { try base.decodeIfPresent(type, forKey: $0) } }

    func nestedContainer<NestedKey: CodingKey>(keyedBy type: NestedKey.Type, forKey key: Key) throws -> KeyedDecodingContainer<NestedKey> {
        try base.nestedContainer(keyedBy: type, forKey: prepareKey(key))
    }

    func nestedUnkeyedContainer(forKey key: Key) throws -> any UnkeyedDecodingContainer { try base.nestedUnkeyedContainer(forKey: prepareKey(key)) }
    func superDecoder() throws -> any Decoder { try base.superDecoder() }
    func superDecoder(forKey key: Key) throws -> any Decoder { try base.superDecoder(forKey: prepareKey(key)) }
}

package extension KeyedDecodingProxy where BaseKey == Key {
    var allKeys: [Key] { base.allKeys }
}

package protocol UniformKeyedEncodingContainer: KeyedEncodingContainerProtocol {
    mutating func encodeValue<T: Encodable>(_ value: T, forKey key: Key) throws
    mutating func encodeOptional<T: Encodable>(_ value: T?, forKey key: Key) throws
}

package extension UniformKeyedEncodingContainer {
    mutating func encodeOptional<T: Encodable>(_ value: T?, forKey key: Key) throws {
        guard let value else { return }
        try encodeValue(value, forKey: key)
    }

    mutating func encode(_ value: Bool, forKey key: Key) throws { try encodeValue(value, forKey: key) }
    mutating func encode(_ value: String, forKey key: Key) throws { try encodeValue(value, forKey: key) }
    mutating func encode(_ value: Double, forKey key: Key) throws { try encodeValue(value, forKey: key) }
    mutating func encode(_ value: Float, forKey key: Key) throws { try encodeValue(value, forKey: key) }
    mutating func encode(_ value: Int, forKey key: Key) throws { try encodeValue(value, forKey: key) }
    mutating func encode(_ value: Int8, forKey key: Key) throws { try encodeValue(value, forKey: key) }
    mutating func encode(_ value: Int16, forKey key: Key) throws { try encodeValue(value, forKey: key) }
    mutating func encode(_ value: Int32, forKey key: Key) throws { try encodeValue(value, forKey: key) }
    mutating func encode(_ value: Int64, forKey key: Key) throws { try encodeValue(value, forKey: key) }
    mutating func encode(_ value: Int128, forKey key: Key) throws { try encodeValue(value, forKey: key) }
    mutating func encode(_ value: UInt, forKey key: Key) throws { try encodeValue(value, forKey: key) }
    mutating func encode(_ value: UInt8, forKey key: Key) throws { try encodeValue(value, forKey: key) }
    mutating func encode(_ value: UInt16, forKey key: Key) throws { try encodeValue(value, forKey: key) }
    mutating func encode(_ value: UInt32, forKey key: Key) throws { try encodeValue(value, forKey: key) }
    mutating func encode(_ value: UInt64, forKey key: Key) throws { try encodeValue(value, forKey: key) }
    mutating func encode(_ value: UInt128, forKey key: Key) throws { try encodeValue(value, forKey: key) }
    mutating func encode<T: Encodable>(_ value: T, forKey key: Key) throws { try encodeValue(value, forKey: key) }

    mutating func encodeIfPresent(_ value: Bool?, forKey key: Key) throws { try encodeOptional(value, forKey: key) }
    mutating func encodeIfPresent(_ value: String?, forKey key: Key) throws { try encodeOptional(value, forKey: key) }
    mutating func encodeIfPresent(_ value: Double?, forKey key: Key) throws { try encodeOptional(value, forKey: key) }
    mutating func encodeIfPresent(_ value: Float?, forKey key: Key) throws { try encodeOptional(value, forKey: key) }
    mutating func encodeIfPresent(_ value: Int?, forKey key: Key) throws { try encodeOptional(value, forKey: key) }
    mutating func encodeIfPresent(_ value: Int8?, forKey key: Key) throws { try encodeOptional(value, forKey: key) }
    mutating func encodeIfPresent(_ value: Int16?, forKey key: Key) throws { try encodeOptional(value, forKey: key) }
    mutating func encodeIfPresent(_ value: Int32?, forKey key: Key) throws { try encodeOptional(value, forKey: key) }
    mutating func encodeIfPresent(_ value: Int64?, forKey key: Key) throws { try encodeOptional(value, forKey: key) }
    mutating func encodeIfPresent(_ value: Int128?, forKey key: Key) throws { try encodeOptional(value, forKey: key) }
    mutating func encodeIfPresent(_ value: UInt?, forKey key: Key) throws { try encodeOptional(value, forKey: key) }
    mutating func encodeIfPresent(_ value: UInt8?, forKey key: Key) throws { try encodeOptional(value, forKey: key) }
    mutating func encodeIfPresent(_ value: UInt16?, forKey key: Key) throws { try encodeOptional(value, forKey: key) }
    mutating func encodeIfPresent(_ value: UInt32?, forKey key: Key) throws { try encodeOptional(value, forKey: key) }
    mutating func encodeIfPresent(_ value: UInt64?, forKey key: Key) throws { try encodeOptional(value, forKey: key) }
    mutating func encodeIfPresent(_ value: UInt128?, forKey key: Key) throws { try encodeOptional(value, forKey: key) }
    mutating func encodeIfPresent<T: Encodable>(_ value: T?, forKey key: Key) throws { try encodeOptional(value, forKey: key) }
}

package protocol UniformScalarEncodingContainer {
    mutating func writeNil() throws
    mutating func writeValue<T: Encodable>(_ value: T) throws
}

package extension UniformScalarEncodingContainer {
    mutating func encodeNil() throws { try writeNil() }
    mutating func encode(_ value: Bool) throws { try writeValue(value) }
    mutating func encode(_ value: String) throws { try writeValue(value) }
    mutating func encode(_ value: Double) throws { try writeValue(value) }
    mutating func encode(_ value: Float) throws { try writeValue(value) }
    mutating func encode(_ value: Int) throws { try writeValue(value) }
    mutating func encode(_ value: Int8) throws { try writeValue(value) }
    mutating func encode(_ value: Int16) throws { try writeValue(value) }
    mutating func encode(_ value: Int32) throws { try writeValue(value) }
    mutating func encode(_ value: Int64) throws { try writeValue(value) }
    mutating func encode(_ value: UInt) throws { try writeValue(value) }
    mutating func encode(_ value: UInt8) throws { try writeValue(value) }
    mutating func encode(_ value: UInt16) throws { try writeValue(value) }
    mutating func encode(_ value: UInt32) throws { try writeValue(value) }
    mutating func encode(_ value: UInt64) throws { try writeValue(value) }
    mutating func encode<T: Encodable>(_ value: T) throws { try writeValue(value) }
}

package extension UniformScalarEncodingContainer where Self: UnkeyedEncodingContainer {
    mutating func encode(_ value: Int128) throws { try writeValue(value) }
    mutating func encode(_ value: UInt128) throws { try writeValue(value) }
}

package extension UniformScalarEncodingContainer where Self: SingleValueEncodingContainer {
    mutating func encode(_ value: Int128) throws { try writeValue(value) }
    mutating func encode(_ value: UInt128) throws { try writeValue(value) }
}

package protocol UniformKeyedDecodingContainer: KeyedDecodingContainerProtocol {
    func decodeValue<T: Decodable>(_ type: T.Type, forKey key: Key) throws -> T
}

package extension UniformKeyedDecodingContainer {
    func decode(_ type: Bool.Type, forKey key: Key) throws -> Bool { try decodeValue(type, forKey: key) }
    func decode(_ type: String.Type, forKey key: Key) throws -> String { try decodeValue(type, forKey: key) }
    func decode(_ type: Double.Type, forKey key: Key) throws -> Double { try decodeValue(type, forKey: key) }
    func decode(_ type: Float.Type, forKey key: Key) throws -> Float { try decodeValue(type, forKey: key) }
    func decode(_ type: Int.Type, forKey key: Key) throws -> Int { try decodeValue(type, forKey: key) }
    func decode(_ type: Int8.Type, forKey key: Key) throws -> Int8 { try decodeValue(type, forKey: key) }
    func decode(_ type: Int16.Type, forKey key: Key) throws -> Int16 { try decodeValue(type, forKey: key) }
    func decode(_ type: Int32.Type, forKey key: Key) throws -> Int32 { try decodeValue(type, forKey: key) }
    func decode(_ type: Int64.Type, forKey key: Key) throws -> Int64 { try decodeValue(type, forKey: key) }
    func decode(_ type: Int128.Type, forKey key: Key) throws -> Int128 { try decodeValue(type, forKey: key) }
    func decode(_ type: UInt.Type, forKey key: Key) throws -> UInt { try decodeValue(type, forKey: key) }
    func decode(_ type: UInt8.Type, forKey key: Key) throws -> UInt8 { try decodeValue(type, forKey: key) }
    func decode(_ type: UInt16.Type, forKey key: Key) throws -> UInt16 { try decodeValue(type, forKey: key) }
    func decode(_ type: UInt32.Type, forKey key: Key) throws -> UInt32 { try decodeValue(type, forKey: key) }
    func decode(_ type: UInt64.Type, forKey key: Key) throws -> UInt64 { try decodeValue(type, forKey: key) }
    func decode(_ type: UInt128.Type, forKey key: Key) throws -> UInt128 { try decodeValue(type, forKey: key) }
    func decode<T: Decodable>(_ type: T.Type, forKey key: Key) throws -> T { try decodeValue(type, forKey: key) }
}
