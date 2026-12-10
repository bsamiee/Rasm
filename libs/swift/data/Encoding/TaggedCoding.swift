// --- [MODELS] --------------------------------------------------------------------------

public struct TaggedCodingKey: CodingKey, Hashable, Sendable {
    public static let tag = Self("_tag")

    public let stringValue: String
    public var intValue: Int? { nil }

    public init(_ stringValue: String) { self.stringValue = stringValue }
    public init?(stringValue: String) { self.stringValue = stringValue }
    public init?(intValue _: Int) { nil }
}

private final class TaggedPayloadState {
    var didOpenKeyedContainer = false
    var failure: EncodingError?

    func fail(_ value: Any, at path: [any CodingKey], description: String) {
        if failure == nil {
            failure = EncodingError.invalidValue(value, EncodingError.Context(codingPath: path, debugDescription: description))
        }
    }
}

private struct TaggedPayloadEncoder: Encoder {
    let base: any Encoder
    let state: TaggedPayloadState

    var codingPath: [any CodingKey] { base.codingPath }
    var userInfo: [CodingUserInfoKey: Any] { base.userInfo }

    func container<Key: CodingKey>(keyedBy type: Key.Type) -> KeyedEncodingContainer<Key> {
        state.didOpenKeyedContainer = true
        return KeyedEncodingContainer(TaggedKeyedEncodingContainer(base: base.container(keyedBy: type), state: state))
    }

    func unkeyedContainer() -> any UnkeyedEncodingContainer {
        RejectingUnkeyedEncodingContainer(codingPath: codingPath)
    }

    func singleValueContainer() -> any SingleValueEncodingContainer {
        RejectingSingleEncodingContainer(codingPath: codingPath)
    }
}

private struct TaggedKeyedEncodingContainer<Key: CodingKey>: KeyedEncodingContainerProtocol {
    var base: KeyedEncodingContainer<Key>
    let state: TaggedPayloadState

    var codingPath: [any CodingKey] { base.codingPath }

    private func isTag(_ key: Key) -> Bool {
        key.stringValue == TaggedCodingKey.tag.stringValue
    }

    private func verified(_ key: Key) throws -> Key {
        guard !isTag(key) else {
            throw EncodingError.invalidValue(key.stringValue, EncodingError.Context(codingPath: codingPath + [key], debugDescription: "Unlabeled payload cannot encode reserved '_tag' key"))
        }
        return key
    }

    mutating func encodeNil(forKey key: Key) throws { try base.encodeNil(forKey: verified(key)) }
    mutating func encode(_ value: Bool, forKey key: Key) throws { try base.encode(value, forKey: verified(key)) }
    mutating func encode(_ value: String, forKey key: Key) throws { try base.encode(value, forKey: verified(key)) }
    mutating func encode(_ value: Double, forKey key: Key) throws { try base.encode(value, forKey: verified(key)) }
    mutating func encode(_ value: Float, forKey key: Key) throws { try base.encode(value, forKey: verified(key)) }
    mutating func encode(_ value: Int, forKey key: Key) throws { try base.encode(value, forKey: verified(key)) }
    mutating func encode(_ value: Int8, forKey key: Key) throws { try base.encode(value, forKey: verified(key)) }
    mutating func encode(_ value: Int16, forKey key: Key) throws { try base.encode(value, forKey: verified(key)) }
    mutating func encode(_ value: Int32, forKey key: Key) throws { try base.encode(value, forKey: verified(key)) }
    mutating func encode(_ value: Int64, forKey key: Key) throws { try base.encode(value, forKey: verified(key)) }
    mutating func encode(_ value: Int128, forKey key: Key) throws { try base.encode(value, forKey: verified(key)) }
    mutating func encode(_ value: UInt, forKey key: Key) throws { try base.encode(value, forKey: verified(key)) }
    mutating func encode(_ value: UInt8, forKey key: Key) throws { try base.encode(value, forKey: verified(key)) }
    mutating func encode(_ value: UInt16, forKey key: Key) throws { try base.encode(value, forKey: verified(key)) }
    mutating func encode(_ value: UInt32, forKey key: Key) throws { try base.encode(value, forKey: verified(key)) }
    mutating func encode(_ value: UInt64, forKey key: Key) throws { try base.encode(value, forKey: verified(key)) }
    mutating func encode(_ value: UInt128, forKey key: Key) throws { try base.encode(value, forKey: verified(key)) }
    mutating func encode<T: Encodable>(_ value: T, forKey key: Key) throws { try base.encode(value, forKey: verified(key)) }

    mutating func nestedContainer<NestedKey: CodingKey>(keyedBy keyType: NestedKey.Type, forKey key: Key) -> KeyedEncodingContainer<NestedKey> {
        guard !isTag(key) else {
            state.fail(key.stringValue, at: codingPath + [key], description: "Unlabeled payload cannot encode reserved '_tag' key")
            return KeyedEncodingContainer(RejectingKeyedEncodingContainer<NestedKey>(codingPath: codingPath + [key]))
        }
        return base.nestedContainer(keyedBy: keyType, forKey: key)
    }

    mutating func nestedUnkeyedContainer(forKey key: Key) -> any UnkeyedEncodingContainer {
        guard !isTag(key) else {
            state.fail(key.stringValue, at: codingPath + [key], description: "Unlabeled payload cannot encode reserved '_tag' key")
            return RejectingUnkeyedEncodingContainer(codingPath: codingPath + [key])
        }
        return base.nestedUnkeyedContainer(forKey: key)
    }

    mutating func superEncoder() -> any Encoder { base.superEncoder() }

    mutating func superEncoder(forKey key: Key) -> any Encoder {
        guard !isTag(key) else {
            state.fail(key.stringValue, at: codingPath + [key], description: "Unlabeled payload cannot encode reserved '_tag' key")
            return RejectingEncoder(codingPath: codingPath + [key])
        }
        return base.superEncoder(forKey: key)
    }
}

private protocol RejectingScalarContainer {
    var codingPath: [any CodingKey] { get }
}

extension RejectingScalarContainer {
    private func fail(_ value: Any) -> EncodingError {
        EncodingError.invalidValue(value, EncodingError.Context(codingPath: codingPath, debugDescription: "Unlabeled payload must encode a keyed container"))
    }

    mutating func encodeNil() throws { throw fail(()) }
    mutating func encode(_ value: Bool) throws { throw fail(value) }
    mutating func encode(_ value: String) throws { throw fail(value) }
    mutating func encode(_ value: Double) throws { throw fail(value) }
    mutating func encode(_ value: Float) throws { throw fail(value) }
    mutating func encode(_ value: Int) throws { throw fail(value) }
    mutating func encode(_ value: Int8) throws { throw fail(value) }
    mutating func encode(_ value: Int16) throws { throw fail(value) }
    mutating func encode(_ value: Int32) throws { throw fail(value) }
    mutating func encode(_ value: Int64) throws { throw fail(value) }
    mutating func encode(_ value: UInt) throws { throw fail(value) }
    mutating func encode(_ value: UInt8) throws { throw fail(value) }
    mutating func encode(_ value: UInt16) throws { throw fail(value) }
    mutating func encode(_ value: UInt32) throws { throw fail(value) }
    mutating func encode(_ value: UInt64) throws { throw fail(value) }
    mutating func encode<T: Encodable>(_ value: T) throws { throw fail(value) }
}

private struct RejectingUnkeyedEncodingContainer: UnkeyedEncodingContainer, RejectingScalarContainer {
    let codingPath: [any CodingKey]
    var count: Int { 0 }

    mutating func nestedContainer<NestedKey: CodingKey>(keyedBy _: NestedKey.Type) -> KeyedEncodingContainer<NestedKey> {
        KeyedEncodingContainer(RejectingKeyedEncodingContainer<NestedKey>(codingPath: codingPath))
    }

    mutating func nestedUnkeyedContainer() -> any UnkeyedEncodingContainer { self }
    mutating func superEncoder() -> any Encoder { RejectingEncoder(codingPath: codingPath) }
}

private struct RejectingSingleEncodingContainer: SingleValueEncodingContainer, RejectingScalarContainer {
    let codingPath: [any CodingKey]
}

private struct RejectingKeyedEncodingContainer<Key: CodingKey>: KeyedEncodingContainerProtocol {
    let codingPath: [any CodingKey]

    private func fail(_ value: Any, key: Key) -> EncodingError {
        EncodingError.invalidValue(value, EncodingError.Context(codingPath: codingPath + [key], debugDescription: "Unlabeled payload must encode a keyed container"))
    }

    mutating func encodeNil(forKey key: Key) throws { throw fail((), key: key) }
    mutating func encode(_ value: Bool, forKey key: Key) throws { throw fail(value, key: key) }
    mutating func encode(_ value: String, forKey key: Key) throws { throw fail(value, key: key) }
    mutating func encode(_ value: Double, forKey key: Key) throws { throw fail(value, key: key) }
    mutating func encode(_ value: Float, forKey key: Key) throws { throw fail(value, key: key) }
    mutating func encode(_ value: Int, forKey key: Key) throws { throw fail(value, key: key) }
    mutating func encode(_ value: Int8, forKey key: Key) throws { throw fail(value, key: key) }
    mutating func encode(_ value: Int16, forKey key: Key) throws { throw fail(value, key: key) }
    mutating func encode(_ value: Int32, forKey key: Key) throws { throw fail(value, key: key) }
    mutating func encode(_ value: Int64, forKey key: Key) throws { throw fail(value, key: key) }
    mutating func encode(_ value: Int128, forKey key: Key) throws { throw fail(value, key: key) }
    mutating func encode(_ value: UInt, forKey key: Key) throws { throw fail(value, key: key) }
    mutating func encode(_ value: UInt8, forKey key: Key) throws { throw fail(value, key: key) }
    mutating func encode(_ value: UInt16, forKey key: Key) throws { throw fail(value, key: key) }
    mutating func encode(_ value: UInt32, forKey key: Key) throws { throw fail(value, key: key) }
    mutating func encode(_ value: UInt64, forKey key: Key) throws { throw fail(value, key: key) }
    mutating func encode(_ value: UInt128, forKey key: Key) throws { throw fail(value, key: key) }
    mutating func encode<T: Encodable>(_ value: T, forKey key: Key) throws { throw fail(value, key: key) }

    mutating func nestedContainer<NestedKey: CodingKey>(keyedBy _: NestedKey.Type, forKey key: Key) -> KeyedEncodingContainer<NestedKey> {
        KeyedEncodingContainer(RejectingKeyedEncodingContainer<NestedKey>(codingPath: codingPath + [key]))
    }

    mutating func nestedUnkeyedContainer(forKey key: Key) -> any UnkeyedEncodingContainer {
        RejectingUnkeyedEncodingContainer(codingPath: codingPath + [key])
    }

    mutating func superEncoder() -> any Encoder { RejectingEncoder(codingPath: codingPath) }
    mutating func superEncoder(forKey key: Key) -> any Encoder { RejectingEncoder(codingPath: codingPath + [key]) }
}

private struct RejectingEncoder: Encoder {
    let codingPath: [any CodingKey]
    var userInfo: [CodingUserInfoKey: Any] { [:] }

    func container<Key: CodingKey>(keyedBy _: Key.Type) -> KeyedEncodingContainer<Key> {
        KeyedEncodingContainer(RejectingKeyedEncodingContainer<Key>(codingPath: codingPath))
    }

    func unkeyedContainer() -> any UnkeyedEncodingContainer { RejectingUnkeyedEncodingContainer(codingPath: codingPath) }
    func singleValueContainer() -> any SingleValueEncodingContainer { RejectingSingleEncodingContainer(codingPath: codingPath) }
}

private struct TaggedPayloadDecoder: Decoder {
    let base: any Decoder

    var codingPath: [any CodingKey] { base.codingPath }
    var userInfo: [CodingUserInfoKey: Any] { base.userInfo }

    func container<Key: CodingKey>(keyedBy type: Key.Type) throws -> KeyedDecodingContainer<Key> {
        KeyedDecodingContainer(TaggedKeyedDecodingContainer(base: try base.container(keyedBy: type)))
    }

    func unkeyedContainer() throws -> any UnkeyedDecodingContainer {
        throw DecodingError.dataCorrupted(DecodingError.Context(codingPath: codingPath, debugDescription: "Unlabeled payload must decode from a keyed container"))
    }

    func singleValueContainer() throws -> any SingleValueDecodingContainer {
        throw DecodingError.dataCorrupted(DecodingError.Context(codingPath: codingPath, debugDescription: "Unlabeled payload must decode from a keyed container"))
    }
}

private struct TaggedKeyedDecodingContainer<Key: CodingKey>: KeyedDecodingContainerProtocol {
    let base: KeyedDecodingContainer<Key>

    var codingPath: [any CodingKey] { base.codingPath }
    var allKeys: [Key] { base.allKeys.filter { key in key.stringValue != TaggedCodingKey.tag.stringValue } }

    private func verified(_ key: Key) throws -> Key {
        guard key.stringValue != TaggedCodingKey.tag.stringValue else {
            throw DecodingError.keyNotFound(key, DecodingError.Context(codingPath: codingPath, debugDescription: "Unlabeled payload cannot decode reserved '_tag' key"))
        }
        return key
    }

    func contains(_ key: Key) -> Bool { key.stringValue != TaggedCodingKey.tag.stringValue && base.contains(key) }
    func decodeNil(forKey key: Key) throws -> Bool { try base.decodeNil(forKey: verified(key)) }
    func decode(_ type: Bool.Type, forKey key: Key) throws -> Bool { try base.decode(type, forKey: verified(key)) }
    func decode(_ type: String.Type, forKey key: Key) throws -> String { try base.decode(type, forKey: verified(key)) }
    func decode(_ type: Double.Type, forKey key: Key) throws -> Double { try base.decode(type, forKey: verified(key)) }
    func decode(_ type: Float.Type, forKey key: Key) throws -> Float { try base.decode(type, forKey: verified(key)) }
    func decode(_ type: Int.Type, forKey key: Key) throws -> Int { try base.decode(type, forKey: verified(key)) }
    func decode(_ type: Int8.Type, forKey key: Key) throws -> Int8 { try base.decode(type, forKey: verified(key)) }
    func decode(_ type: Int16.Type, forKey key: Key) throws -> Int16 { try base.decode(type, forKey: verified(key)) }
    func decode(_ type: Int32.Type, forKey key: Key) throws -> Int32 { try base.decode(type, forKey: verified(key)) }
    func decode(_ type: Int64.Type, forKey key: Key) throws -> Int64 { try base.decode(type, forKey: verified(key)) }
    func decode(_ type: Int128.Type, forKey key: Key) throws -> Int128 { try base.decode(type, forKey: verified(key)) }
    func decode(_ type: UInt.Type, forKey key: Key) throws -> UInt { try base.decode(type, forKey: verified(key)) }
    func decode(_ type: UInt8.Type, forKey key: Key) throws -> UInt8 { try base.decode(type, forKey: verified(key)) }
    func decode(_ type: UInt16.Type, forKey key: Key) throws -> UInt16 { try base.decode(type, forKey: verified(key)) }
    func decode(_ type: UInt32.Type, forKey key: Key) throws -> UInt32 { try base.decode(type, forKey: verified(key)) }
    func decode(_ type: UInt64.Type, forKey key: Key) throws -> UInt64 { try base.decode(type, forKey: verified(key)) }
    func decode(_ type: UInt128.Type, forKey key: Key) throws -> UInt128 { try base.decode(type, forKey: verified(key)) }
    func decode<T: Decodable>(_ type: T.Type, forKey key: Key) throws -> T { try base.decode(type, forKey: verified(key)) }

    func nestedContainer<NestedKey: CodingKey>(keyedBy type: NestedKey.Type, forKey key: Key) throws -> KeyedDecodingContainer<NestedKey> {
        try base.nestedContainer(keyedBy: type, forKey: verified(key))
    }

    func nestedUnkeyedContainer(forKey key: Key) throws -> any UnkeyedDecodingContainer {
        try base.nestedUnkeyedContainer(forKey: verified(key))
    }

    func superDecoder() throws -> any Decoder { try base.superDecoder() }
    func superDecoder(forKey key: Key) throws -> any Decoder { try base.superDecoder(forKey: verified(key)) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

@attached(extension, conformances: Encodable, names: named(encode(to:)))
public macro TaggedEncodable() = #externalMacro(module: "CodingMacros", type: "TaggedEncodableMacro")

@attached(extension, conformances: Decodable, names: named(init(from:)))
public macro TaggedDecodable() = #externalMacro(module: "CodingMacros", type: "TaggedDecodableMacro")

extension KeyedEncodingContainer {
    public mutating func encodeField<T: Encodable>(_ value: T, forKey key: Key) throws {
        try encode(value, forKey: key)
    }

    public mutating func encodeField<T: Encodable>(_ value: T?, forKey key: Key) throws {
        try encodeIfPresent(value, forKey: key)
    }
}

extension KeyedDecodingContainer {
    public func decodeField<T: Decodable>(forKey key: Key, as _: T.Type = T.self) throws -> T {
        try decode(T.self, forKey: key)
    }

    public func decodeField<T: Decodable>(forKey key: Key, as _: T?.Type = T?.self) throws -> T? {
        try decodeIfPresent(T.self, forKey: key)
    }
}

extension Encoder {
    public func encodeTaggedPayload<Payload: Encodable>(_ payload: Payload) throws {
        let state = TaggedPayloadState()
        try payload.encode(to: TaggedPayloadEncoder(base: self, state: state))
        if let failure = state.failure { throw failure }
        guard state.didOpenKeyedContainer else {
            throw EncodingError.invalidValue(payload, EncodingError.Context(codingPath: codingPath, debugDescription: "Unlabeled payload must encode a keyed container"))
        }
    }
}

extension Decoder {
    public func decodeTaggedPayload<Payload: Decodable>(_: Payload.Type = Payload.self) throws -> Payload {
        try Payload(from: TaggedPayloadDecoder(base: self))
    }
}
