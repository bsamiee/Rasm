// --- [TYPES] ---------------------------------------------------------------------------

public enum TagCasing: Sendable { case declared, capitalized }

// --- [MODELS] --------------------------------------------------------------------------

private final class TaggedPayloadState {
    var didOpenKeyedContainer = false
    var failure: EncodingError?
}

private struct TaggedPayloadEncoder: Encoder {
    let base: any Encoder
    let tag: StringCodingKey
    let state: TaggedPayloadState

    var codingPath: [any CodingKey] { base.codingPath }
    var userInfo: [CodingUserInfoKey: Any] { base.userInfo }

    func container<Key: CodingKey>(keyedBy type: Key.Type) -> KeyedEncodingContainer<Key> {
        state.didOpenKeyedContainer = true
        return KeyedEncodingContainer(TaggedKeyedEncodingContainer(base: base.container(keyedBy: type), tag: tag, state: state))
    }

    func unkeyedContainer() -> any UnkeyedEncodingContainer { RejectingUnkeyedEncodingContainer(codingPath: codingPath) }

    func singleValueContainer() -> any SingleValueEncodingContainer { RejectingSingleEncodingContainer(codingPath: codingPath) }
}

private struct TaggedKeyedEncodingContainer<Key: CodingKey>: KeyedEncodingProxy {
    var base: KeyedEncodingContainer<Key>
    let tag: StringCodingKey
    let state: TaggedPayloadState

    private func refusal(of key: Key) -> EncodingError? {
        key.stringValue == tag.stringValue
            ? EncodingError.invalidValue(key.stringValue, EncodingError.Context(codingPath: codingPath + [key], debugDescription: "Unlabeled payload cannot encode reserved '\(tag.stringValue)' key"))
            : nil
    }

    private func refuses(_ key: Key) -> Bool {
        let refusal = refusal(of: key)
        state.failure = state.failure ?? refusal
        return refusal != nil
    }

    func prepareKey(_ key: Key) throws -> Key {
        if let refusal = refusal(of: key) { throw refusal }
        return key
    }

    mutating func nestedContainer<NestedKey: CodingKey>(keyedBy keyType: NestedKey.Type, forKey key: Key) -> KeyedEncodingContainer<NestedKey> {
        guard !refuses(key) else { return KeyedEncodingContainer(RejectingKeyedEncodingContainer<NestedKey>(codingPath: codingPath + [key])) }
        return base.nestedContainer(keyedBy: keyType, forKey: key)
    }

    mutating func nestedUnkeyedContainer(forKey key: Key) -> any UnkeyedEncodingContainer {
        guard !refuses(key) else { return RejectingUnkeyedEncodingContainer(codingPath: codingPath + [key]) }
        return base.nestedUnkeyedContainer(forKey: key)
    }

    mutating func superEncoder(forKey key: Key) -> any Encoder {
        guard !refuses(key) else { return RejectingEncoder(codingPath: codingPath + [key]) }
        return base.superEncoder(forKey: key)
    }
}

private struct RejectingUnkeyedEncodingContainer: UnkeyedEncodingContainer, UniformScalarEncodingContainer {
    let codingPath: [any CodingKey]
    var count: Int { 0 }

    mutating func writeNil() throws { throw invalidPayload((), at: codingPath) }
    mutating func writeValue<T: Encodable>(_ value: T) throws { throw invalidPayload(value, at: codingPath) }

    mutating func nestedContainer<NestedKey: CodingKey>(keyedBy _: NestedKey.Type) -> KeyedEncodingContainer<NestedKey> {
        KeyedEncodingContainer(RejectingKeyedEncodingContainer<NestedKey>(codingPath: codingPath))
    }

    mutating func nestedUnkeyedContainer() -> any UnkeyedEncodingContainer { self }
    mutating func superEncoder() -> any Encoder { RejectingEncoder(codingPath: codingPath) }
}

private struct RejectingSingleEncodingContainer: SingleValueEncodingContainer, UniformScalarEncodingContainer {
    let codingPath: [any CodingKey]

    mutating func writeNil() throws { throw invalidPayload((), at: codingPath) }
    mutating func writeValue<T: Encodable>(_ value: T) throws { throw invalidPayload(value, at: codingPath) }
}

private struct RejectingKeyedEncodingContainer<Key: CodingKey>: UniformKeyedEncodingContainer {
    let codingPath: [any CodingKey]

    mutating func encodeNil(forKey key: Key) throws { throw invalidPayload((), at: codingPath + [key]) }
    mutating func encodeValue<T: Encodable>(_ value: T, forKey key: Key) throws { throw invalidPayload(value, at: codingPath + [key]) }

    mutating func nestedContainer<NestedKey: CodingKey>(keyedBy _: NestedKey.Type, forKey key: Key) -> KeyedEncodingContainer<NestedKey> {
        KeyedEncodingContainer(RejectingKeyedEncodingContainer<NestedKey>(codingPath: codingPath + [key]))
    }

    mutating func nestedUnkeyedContainer(forKey key: Key) -> any UnkeyedEncodingContainer { RejectingUnkeyedEncodingContainer(codingPath: codingPath + [key]) }

    mutating func superEncoder() -> any Encoder { RejectingEncoder(codingPath: codingPath) }
    mutating func superEncoder(forKey key: Key) -> any Encoder { RejectingEncoder(codingPath: codingPath + [key]) }
}

private struct RejectingEncoder: Encoder {
    let codingPath: [any CodingKey]
    var userInfo: [CodingUserInfoKey: Any] { [:] }

    func container<Key: CodingKey>(keyedBy _: Key.Type) -> KeyedEncodingContainer<Key> { KeyedEncodingContainer(RejectingKeyedEncodingContainer<Key>(codingPath: codingPath)) }

    func unkeyedContainer() -> any UnkeyedEncodingContainer { RejectingUnkeyedEncodingContainer(codingPath: codingPath) }
    func singleValueContainer() -> any SingleValueEncodingContainer { RejectingSingleEncodingContainer(codingPath: codingPath) }
}

private struct TaggedPayloadDecoder: Decoder {
    let base: any Decoder
    let tag: StringCodingKey

    var codingPath: [any CodingKey] { base.codingPath }
    var userInfo: [CodingUserInfoKey: Any] { base.userInfo }

    func container<Key: CodingKey>(keyedBy type: Key.Type) throws -> KeyedDecodingContainer<Key> {
        KeyedDecodingContainer(TaggedKeyedDecodingContainer(base: try base.container(keyedBy: type), tag: tag))
    }

    func unkeyedContainer() throws -> any UnkeyedDecodingContainer {
        throw DecodingError.dataCorrupted(DecodingError.Context(codingPath: codingPath, debugDescription: "Unlabeled payload must decode from a keyed container"))
    }

    func singleValueContainer() throws -> any SingleValueDecodingContainer {
        throw DecodingError.dataCorrupted(DecodingError.Context(codingPath: codingPath, debugDescription: "Unlabeled payload must decode from a keyed container"))
    }
}

private struct TaggedKeyedDecodingContainer<Key: CodingKey>: KeyedDecodingProxy {
    let base: KeyedDecodingContainer<Key>
    let tag: StringCodingKey

    var allKeys: [Key] { base.allKeys.filter { key in key.stringValue != tag.stringValue } }

    func prepareKey(_ key: Key) throws -> Key {
        guard key.stringValue != tag.stringValue else {
            throw DecodingError.keyNotFound(key, DecodingError.Context(codingPath: codingPath, debugDescription: "Unlabeled payload cannot decode reserved '\(tag.stringValue)' key"))
        }
        return key
    }

    func contains(_ key: Key) -> Bool { key.stringValue != tag.stringValue && base.contains(key) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

private func invalidPayload(_ value: Any, at path: [any CodingKey]) -> EncodingError {
    EncodingError.invalidValue(value, EncodingError.Context(codingPath: path, debugDescription: "Unlabeled payload must encode a keyed container"))
}

@attached(extension, conformances: Encodable, names: named(encode(to:))) public macro TaggedEncodable(tag: StringCodingKey = .tag, cases: TagCasing = .declared) =
    #externalMacro(module: "SyntaxMacros", type: "TaggedEncodableMacro")

@attached(extension, conformances: Decodable, names: named(init(from:))) public macro TaggedDecodable(tag: StringCodingKey = .tag, cases: TagCasing = .declared) =
    #externalMacro(module: "SyntaxMacros", type: "TaggedDecodableMacro")

@attached(extension, conformances: Codable, names: named(encode(to:)), named(init(from:))) public macro TaggedCodable(tag: StringCodingKey = .tag, cases: TagCasing = .declared) =
    #externalMacro(module: "SyntaxMacros", type: "TaggedCodableMacro")

extension KeyedEncodingContainer {
    public mutating func encodeField<T: Encodable>(_ value: T, forKey key: Key) throws { try encode(value, forKey: key) }

    public mutating func encodeField<T: Encodable>(_ value: T?, forKey key: Key) throws { try encodeIfPresent(value, forKey: key) }
}

extension KeyedDecodingContainer {
    public func decodeField<T: Decodable>(forKey key: Key, as _: T.Type = T.self) throws -> T { try decode(T.self, forKey: key) }

    public func decodeField<T: Decodable>(forKey key: Key, as _: T?.Type = T?.self) throws -> T? { try decodeIfPresent(T.self, forKey: key) }
}

extension Encoder {
    public func encodeTaggedPayload<Payload: Encodable>(_ payload: Payload, tag: StringCodingKey = .tag) throws {
        let state = TaggedPayloadState()
        try payload.encode(to: TaggedPayloadEncoder(base: self, tag: tag, state: state))
        if let failure = state.failure { throw failure }
        guard state.didOpenKeyedContainer else { throw invalidPayload(payload, at: codingPath) }
    }
}

extension Decoder {
    public func decodeTaggedPayload<Payload: Decodable>(_: Payload.Type = Payload.self, tag: StringCodingKey = .tag) throws -> Payload { try Payload(from: TaggedPayloadDecoder(base: self, tag: tag)) }
}
