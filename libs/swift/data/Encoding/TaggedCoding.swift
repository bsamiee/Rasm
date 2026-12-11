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
        failure = failure ?? EncodingError.invalidValue(value, EncodingError.Context(codingPath: path, debugDescription: description))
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

private struct TaggedKeyedEncodingContainer<Key: CodingKey>: KeyedEncodingProxy {
    var base: KeyedEncodingContainer<Key>
    let state: TaggedPayloadState

    private func isTag(_ key: Key) -> Bool {
        key.stringValue == TaggedCodingKey.tag.stringValue
    }

    func prepareKey(_ key: Key) throws -> Key {
        guard !isTag(key) else {
            throw EncodingError.invalidValue(key.stringValue, EncodingError.Context(codingPath: codingPath + [key], debugDescription: "Unlabeled payload cannot encode reserved '_tag' key"))
        }
        return key
    }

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

    mutating func superEncoder(forKey key: Key) -> any Encoder {
        guard !isTag(key) else {
            state.fail(key.stringValue, at: codingPath + [key], description: "Unlabeled payload cannot encode reserved '_tag' key")
            return RejectingEncoder(codingPath: codingPath + [key])
        }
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

private struct TaggedKeyedDecodingContainer<Key: CodingKey>: KeyedDecodingProxy {
    let base: KeyedDecodingContainer<Key>

    var allKeys: [Key] { base.allKeys.filter { key in key.stringValue != TaggedCodingKey.tag.stringValue } }

    func prepareKey(_ key: Key) throws -> Key {
        guard key.stringValue != TaggedCodingKey.tag.stringValue else {
            throw DecodingError.keyNotFound(key, DecodingError.Context(codingPath: codingPath, debugDescription: "Unlabeled payload cannot decode reserved '_tag' key"))
        }
        return key
    }

    func contains(_ key: Key) -> Bool { key.stringValue != TaggedCodingKey.tag.stringValue && base.contains(key) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

private func invalidPayload(_ value: Any, at path: [any CodingKey]) -> EncodingError {
    EncodingError.invalidValue(value, EncodingError.Context(codingPath: path, debugDescription: "Unlabeled payload must encode a keyed container"))
}

@attached(extension, conformances: Encodable, names: named(encode(to:)))
public macro TaggedEncodable() = #externalMacro(module: "SyntaxMacros", type: "TaggedEncodableMacro")

@attached(extension, conformances: Decodable, names: named(init(from:)))
public macro TaggedDecodable() = #externalMacro(module: "SyntaxMacros", type: "TaggedDecodableMacro")

@attached(extension, conformances: Codable, names: named(encode(to:)), named(init(from:)))
public macro TaggedCodable() = #externalMacro(module: "SyntaxMacros", type: "TaggedCodableMacro")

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
            throw invalidPayload(payload, at: codingPath)
        }
    }
}

extension Decoder {
    public func decodeTaggedPayload<Payload: Decodable>(_: Payload.Type = Payload.self) throws -> Payload {
        try Payload(from: TaggedPayloadDecoder(base: self))
    }
}
