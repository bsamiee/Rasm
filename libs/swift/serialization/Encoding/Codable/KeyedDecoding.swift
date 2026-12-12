// --- [TYPES] ---------------------------------------------------------------------------

package protocol KeyedDecodingAdapter: KeyedDecodingContainerProtocol {
    associatedtype BaseKey: CodingKey = Key
    var base: KeyedDecodingContainer<BaseKey> { get }
    func prepareKey(_ key: Key) throws -> BaseKey
    func prepareOptionalKey(_ key: Key) throws -> BaseKey?
}

package extension KeyedDecodingAdapter {
    var codingPath: [any CodingKey] { base.codingPath }

    func prepareOptionalKey(_ key: Key) throws -> BaseKey? { contains(key) ? try prepareKey(key) : nil }

    func decodeNil(forKey key: Key) throws -> Bool { try base.decodeNil(forKey: prepareKey(key)) }
    func decode(_ type: Int128.Type, forKey key: Key) throws -> Int128 { try base.decode(type, forKey: prepareKey(key)) }
    func decode(_ type: UInt128.Type, forKey key: Key) throws -> UInt128 { try base.decode(type, forKey: prepareKey(key)) }
    func decode<T: Decodable>(_ type: T.Type, forKey key: Key) throws -> T { try base.decode(type, forKey: prepareKey(key)) }

    func decodeIfPresent(_ type: Int128.Type, forKey key: Key) throws -> Int128? { try prepareOptionalKey(key).flatMap { try base.decodeIfPresent(type, forKey: $0) } }
    func decodeIfPresent(_ type: UInt128.Type, forKey key: Key) throws -> UInt128? { try prepareOptionalKey(key).flatMap { try base.decodeIfPresent(type, forKey: $0) } }
    func decodeIfPresent<T: Decodable>(_ type: T.Type, forKey key: Key) throws -> T? { try prepareOptionalKey(key).flatMap { try base.decodeIfPresent(type, forKey: $0) } }

    func nestedContainer<NestedKey: CodingKey>(keyedBy type: NestedKey.Type, forKey key: Key) throws -> KeyedDecodingContainer<NestedKey> {
        try base.nestedContainer(keyedBy: type, forKey: prepareKey(key))
    }

    func nestedUnkeyedContainer(forKey key: Key) throws -> any UnkeyedDecodingContainer { try base.nestedUnkeyedContainer(forKey: prepareKey(key)) }
    func superDecoder() throws -> any Decoder { try base.superDecoder() }
    func superDecoder(forKey key: Key) throws -> any Decoder { try base.superDecoder(forKey: prepareKey(key)) }
}

package extension KeyedDecodingAdapter where BaseKey == Key { var allKeys: [Key] { base.allKeys } }
