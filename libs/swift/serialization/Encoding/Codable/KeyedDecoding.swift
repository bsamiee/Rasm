// --- [TYPES] ---------------------------------------------------------------------------

package protocol KeyedDecodingAdapter: KeyedDecodingContainerProtocol {
    associatedtype BaseKey: CodingKey = Key
    var base: KeyedDecodingContainer<BaseKey> { get }
    func prepareKey(_ key: Key) throws(DecodingError) -> BaseKey
    func prepareOptionalKey(_ key: Key) throws(DecodingError) -> BaseKey?
}

extension KeyedDecodingAdapter {
    package var codingPath: [any CodingKey] { base.codingPath }

    package func prepareOptionalKey(_ key: Key) throws(DecodingError) -> BaseKey? { contains(key) ? try prepareKey(key) : nil }

    package func decodeNil(forKey key: Key) throws(DecodingError) -> Bool { try DecodingError.converting(at: codingPath + [key]) { try base.decodeNil(forKey: prepareKey(key)) } }
    package func decode(_ type: Int128.Type, forKey key: Key) throws(DecodingError) -> Int128 {
        try DecodingError.converting(at: codingPath + [key]) { try base.decode(type, forKey: prepareKey(key)) }
    }
    package func decode(_ type: UInt128.Type, forKey key: Key) throws(DecodingError) -> UInt128 {
        try DecodingError.converting(at: codingPath + [key]) { try base.decode(type, forKey: prepareKey(key)) }
    }
    package func decode<T: Decodable>(_ type: T.Type, forKey key: Key) throws(DecodingError) -> T {
        try DecodingError.converting(at: codingPath + [key]) { try base.decode(type, forKey: prepareKey(key)) }
    }

    package func decodeIfPresent(_ type: Int128.Type, forKey key: Key) throws(DecodingError) -> Int128? {
        try DecodingError.converting(at: codingPath + [key]) { try prepareOptionalKey(key).flatMap { try base.decodeIfPresent(type, forKey: $0) } }
    }
    package func decodeIfPresent(_ type: UInt128.Type, forKey key: Key) throws(DecodingError) -> UInt128? {
        try DecodingError.converting(at: codingPath + [key]) { try prepareOptionalKey(key).flatMap { try base.decodeIfPresent(type, forKey: $0) } }
    }
    package func decodeIfPresent<T: Decodable>(_ type: T.Type, forKey key: Key) throws(DecodingError) -> T? {
        try DecodingError.converting(at: codingPath + [key]) { try prepareOptionalKey(key).flatMap { try base.decodeIfPresent(type, forKey: $0) } }
    }

    package func nestedContainer<NestedKey: CodingKey>(keyedBy type: NestedKey.Type, forKey key: Key) throws(DecodingError) -> KeyedDecodingContainer<NestedKey> {
        try DecodingError.converting(at: codingPath + [key]) { try base.nestedContainer(keyedBy: type, forKey: prepareKey(key)) }
    }

    package func nestedUnkeyedContainer(forKey key: Key) throws(DecodingError) -> any UnkeyedDecodingContainer {
        try DecodingError.converting(at: codingPath + [key]) { try base.nestedUnkeyedContainer(forKey: prepareKey(key)) }
    }
    package func superDecoder() throws(DecodingError) -> any Decoder { try DecodingError.converting(at: codingPath) { try base.superDecoder() } }
    package func superDecoder(forKey key: Key) throws(DecodingError) -> any Decoder { try DecodingError.converting(at: codingPath + [key]) { try base.superDecoder(forKey: prepareKey(key)) } }
}

extension KeyedDecodingAdapter where BaseKey == Key { package var allKeys: [Key] { base.allKeys } }
