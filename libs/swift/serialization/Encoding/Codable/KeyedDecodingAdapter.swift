// --- [TYPES] ---------------------------------------------------------------------------

package protocol KeyedDecodingAdapter: KeyedDecodingContainerProtocol {
    associatedtype BaseKey: CodingKey = Key

    var base: KeyedDecodingContainer<BaseKey> { get }

    func prepareKey(_ key: Key) throws(any Error) -> BaseKey
}

extension KeyedDecodingAdapter {
    package var codingPath: [any CodingKey] { base.codingPath }

    package func decodeNil(forKey key: Key) throws(any Error) -> Bool { try base.decodeNil(forKey: prepareKey(key)) }
    package func decode(_ type: Int128.Type, forKey key: Key) throws(any Error) -> Int128 { try base.decode(type, forKey: prepareKey(key)) }
    package func decode(_ type: UInt128.Type, forKey key: Key) throws(any Error) -> UInt128 { try base.decode(type, forKey: prepareKey(key)) }
    package func decode<Value: Decodable>(_ type: Value.Type, forKey key: Key) throws(any Error) -> Value { try base.decode(type, forKey: prepareKey(key)) }

    package func nestedContainer<NestedKey: CodingKey>(keyedBy type: NestedKey.Type, forKey key: Key) throws(any Error) -> KeyedDecodingContainer<NestedKey> {
        try base.nestedContainer(keyedBy: type, forKey: prepareKey(key))
    }

    package func nestedUnkeyedContainer(forKey key: Key) throws(any Error) -> any UnkeyedDecodingContainer { try base.nestedUnkeyedContainer(forKey: prepareKey(key)) }

    package func superDecoder() throws(any Error) -> any Decoder { try base.superDecoder() }
    package func superDecoder(forKey key: Key) throws(any Error) -> any Decoder { try base.superDecoder(forKey: prepareKey(key)) }
}
