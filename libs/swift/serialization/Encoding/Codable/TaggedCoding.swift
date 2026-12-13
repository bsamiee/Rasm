// --- [TYPES] ---------------------------------------------------------------------------

public enum TagCasing: Sendable {
    case declared

    /// Uppercase the first character and preserve the remainder of the declared case name.
    case capitalized
}

// --- [MODELS] --------------------------------------------------------------------------

public struct StringCodingKey: CodingKey, CustomStringConvertible, ExpressibleByStringLiteral, Hashable, Sendable {
    public static let tag: Self = "_tag"

    public let stringValue: String
    public var intValue: Int? { nil }
    public var description: String { stringValue }

    public init(stringValue: String) { self.stringValue = stringValue }
    public init(stringLiteral stringValue: String) { self.stringValue = stringValue }
    public init?(intValue _: Int) { nil }
}

private final class TaggedPayloadState {
    enum Shape {
        case unwritten
        case keyed
        case rejected(EncodingError)
    }

    private(set) var shape = Shape.unwritten

    func openKeyedContainer() {
        shape =
            switch shape {
            case .unwritten: .keyed
            case .keyed, .rejected: shape
            }
    }

    func reject(_ error: EncodingError) {
        shape =
            switch shape {
            case .unwritten, .keyed: .rejected(error)
            case .rejected: shape
            }
    }

    func verify(invalidShape: EncodingError) throws(EncodingError) {
        let outcome: Result<Void, EncodingError> =
            switch shape {
            case .unwritten: .failure(invalidShape)
            case .keyed: .success(())
            case .rejected(let failure): .failure(failure)
            }
        try outcome.get()
    }
}

private struct TaggedPayloadEncoder: Encoder {
    let base: any Encoder
    let tag: StringCodingKey
    let reserved: Set<String>
    let state: TaggedPayloadState
    let invalidShape: EncodingError

    var codingPath: [any CodingKey] { base.codingPath }
    var userInfo: [CodingUserInfoKey: Any] { base.userInfo }

    func container<Key: CodingKey>(keyedBy type: Key.Type) -> KeyedEncodingContainer<Key> {
        state.openKeyedContainer()
        return KeyedEncodingContainer(TaggedKeyedEncodingContainer(base: base.container(keyedBy: type), tag: tag, reserved: reserved, state: state))
    }

    func unkeyedContainer() -> any UnkeyedEncodingContainer { rejectShape() }

    func singleValueContainer() -> any SingleValueEncodingContainer { rejectShape() }

    private func rejectShape() -> RejectingEncoder {
        state.reject(invalidShape)
        return RejectingEncoder(codingPath: codingPath, failure: invalidShape)
    }
}

private struct TaggedKeyedEncodingContainer<Key: CodingKey>: KeyedEncodingContainerProtocol {
    var base: KeyedEncodingContainer<Key>
    let tag: StringCodingKey
    let reserved: Set<String>
    let state: TaggedPayloadState

    var codingPath: [any CodingKey] { base.codingPath }

    private func rejected(_ key: any CodingKey) -> RejectingEncoder? {
        let name = key.stringValue
        switch reserved.contains(name) ? name : nil {
        case nil: return nil
        case let blocked?:
            let path = codingPath + [key]
            let keyDescription = blocked == tag.stringValue ? "reserved '\(blocked)' key" : "sibling key '\(blocked)'"
            let failure = EncodingError.invalidValue(blocked, .init(codingPath: path, debugDescription: "Unlabeled payload cannot encode \(keyDescription)"))
            state.reject(failure)
            return RejectingEncoder(codingPath: path, failure: failure)
        }
    }

    private func validated(_ key: Key) throws(EncodingError) -> Key {
        switch rejected(key) {
        case let slot?: throw slot.failure
        case nil: key
        }
    }

    mutating func encodeNil(forKey key: Key) throws(EncodingError) { try EncodingError.converting(Optional<Never>.none as Any, at: codingPath + [key]) { try base.encodeNil(forKey: validated(key)) } }
    mutating func encode(_ value: Int128, forKey key: Key) throws(EncodingError) { try EncodingError.converting(value, at: codingPath + [key]) { try base.encode(value, forKey: validated(key)) } }
    mutating func encode(_ value: UInt128, forKey key: Key) throws(EncodingError) { try EncodingError.converting(value, at: codingPath + [key]) { try base.encode(value, forKey: validated(key)) } }
    mutating func encode<Value: Encodable>(_ value: Value, forKey key: Key) throws(EncodingError) {
        try EncodingError.converting(value, at: codingPath + [key]) { try base.encode(value, forKey: validated(key)) }
    }
    mutating func encodeConditional<Value: AnyObject & Encodable>(_ value: Value, forKey key: Key) throws(EncodingError) {
        try EncodingError.converting(value, at: codingPath + [key]) { try base.encodeConditional(value, forKey: validated(key)) }
    }

    mutating func nestedContainer<NestedKey: CodingKey>(keyedBy keyType: NestedKey.Type, forKey key: Key) -> KeyedEncodingContainer<NestedKey> {
        rejected(key)?.container(keyedBy: keyType) ?? base.nestedContainer(keyedBy: keyType, forKey: key)
    }

    mutating func nestedUnkeyedContainer(forKey key: Key) -> any UnkeyedEncodingContainer {
        switch rejected(key) {
        case let slot?: slot
        case nil: base.nestedUnkeyedContainer(forKey: key)
        }
    }

    mutating func superEncoder() -> any Encoder {
        let child = base.superEncoder()
        return switch child.codingPath.dropFirst(codingPath.count).first.flatMap(rejected) {
        case let slot?: slot
        case nil: child
        }
    }

    mutating func superEncoder(forKey key: Key) -> any Encoder {
        switch rejected(key) {
        case let slot?: slot
        case nil: base.superEncoder(forKey: key)
        }
    }
}

private struct RejectingKeyedEncodingContainer<Key: CodingKey>: KeyedEncodingContainerProtocol {
    let base: RejectingEncoder
    var codingPath: [any CodingKey] { base.codingPath }

    mutating func encodeNil(forKey _: Key) throws(EncodingError) { throw base.failure }
    mutating func encode(_: Int128, forKey _: Key) throws(EncodingError) { throw base.failure }
    mutating func encode(_: UInt128, forKey _: Key) throws(EncodingError) { throw base.failure }
    mutating func encode<T: Encodable>(_: T, forKey _: Key) throws(EncodingError) { throw base.failure }

    mutating func nestedContainer<NestedKey: CodingKey>(keyedBy type: NestedKey.Type, forKey key: Key) -> KeyedEncodingContainer<NestedKey> { base.appending(key).container(keyedBy: type) }

    mutating func nestedUnkeyedContainer(forKey key: Key) -> any UnkeyedEncodingContainer { base.appending(key) }

    mutating func superEncoder() -> any Encoder { base }
    mutating func superEncoder(forKey key: Key) -> any Encoder { base.appending(key) }
}

private struct RejectingEncoder: Encoder, UnkeyedEncodingContainer, SingleValueEncodingContainer {
    let codingPath: [any CodingKey]
    let failure: EncodingError
    var userInfo: [CodingUserInfoKey: Any] { [:] }

    func appending(_ key: any CodingKey) -> Self { Self(codingPath: codingPath + [key], failure: failure) }

    func container<Key: CodingKey>(keyedBy _: Key.Type) -> KeyedEncodingContainer<Key> { KeyedEncodingContainer(RejectingKeyedEncodingContainer<Key>(base: self)) }

    var count: Int { 0 }
    func unkeyedContainer() -> any UnkeyedEncodingContainer { self }
    func singleValueContainer() -> any SingleValueEncodingContainer { self }
    func encodeNil() throws(EncodingError) { throw failure }
    func encode(_: Int128) throws(EncodingError) { throw failure }
    func encode(_: UInt128) throws(EncodingError) { throw failure }
    func encode<Value: Encodable>(_: Value) throws(EncodingError) { throw failure }
    func nestedContainer<NestedKey: CodingKey>(keyedBy type: NestedKey.Type) -> KeyedEncodingContainer<NestedKey> { container(keyedBy: type) }
    func nestedUnkeyedContainer() -> any UnkeyedEncodingContainer { self }
    func superEncoder() -> any Encoder { self }
}

private final class TaggedPayloadDecoder: Decoder {
    enum Shape {
        case unopened
        case keyed
    }

    let base: any Decoder
    let tag: StringCodingKey
    let reserved: Set<String>
    private(set) var shape = Shape.unopened

    var codingPath: [any CodingKey] { base.codingPath }
    var userInfo: [CodingUserInfoKey: Any] { base.userInfo }

    init(base: any Decoder, tag: StringCodingKey, reserved: Set<String>) {
        self.base = base
        self.tag = tag
        self.reserved = reserved
    }

    func container<Key: CodingKey>(keyedBy type: Key.Type) throws(DecodingError) -> KeyedDecodingContainer<Key> {
        let fields = try DecodingError.converting(at: codingPath) { try base.container(keyedBy: type) }
        shape = .keyed
        return KeyedDecodingContainer(TaggedKeyedDecodingContainer(base: fields, tag: tag, reserved: reserved))
    }

    func unkeyedContainer() throws(DecodingError) -> any UnkeyedDecodingContainer {
        throw .dataCorrupted(DecodingError.Context(codingPath: codingPath, debugDescription: "Unlabeled payload must decode from a keyed container"))
    }

    func singleValueContainer() throws(DecodingError) -> any SingleValueDecodingContainer {
        throw .dataCorrupted(DecodingError.Context(codingPath: codingPath, debugDescription: "Unlabeled payload must decode from a keyed container"))
    }
}

private struct TaggedKeyedDecodingContainer<Key: CodingKey>: KeyedDecodingAdapter {
    let base: KeyedDecodingContainer<Key>
    let tag: StringCodingKey
    let reserved: Set<String>

    var allKeys: [Key] { base.allKeys.filter { key in !reserved.contains(key.stringValue) } }

    func prepareKey(_ key: Key) throws(DecodingError) -> Key {
        try validate(key)
        return key
    }

    func contains(_ key: Key) -> Bool { !reserved.contains(key.stringValue) && base.contains(key) }

    func superDecoder() throws(DecodingError) -> any Decoder {
        let child = try DecodingError.converting(at: codingPath) { try base.superDecoder() }
        _ = try child.codingPath.dropFirst(codingPath.count).first.map(validate)
        return child
    }

    private func validate(_ key: any CodingKey) throws(DecodingError) {
        switch key.stringValue {
        case tag.stringValue: throw .keyNotFound(key, .init(codingPath: codingPath, debugDescription: "Unlabeled payload cannot decode reserved '\(tag.stringValue)' key"))
        case let collision where reserved.contains(collision): throw .keyNotFound(key, .init(codingPath: codingPath, debugDescription: "Unlabeled payload cannot decode sibling key '\(collision)'"))
        default: ()
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

private func invalidPayload(_ value: Any, at path: [any CodingKey]) -> EncodingError {
    EncodingError.invalidValue(value, EncodingError.Context(codingPath: path, debugDescription: "Unlabeled payload must encode a keyed container"))
}

@attached(extension, conformances: Encodable, names: named(encode(to:))) public macro TaggedEncodable(tag: StringCodingKey = .tag, cases: TagCasing = .declared) =
    #externalMacro(module: "EncodingMacros", type: "TaggedCodableMacro")

@attached(extension, conformances: Decodable, names: named(init(from:))) public macro TaggedDecodable(tag: StringCodingKey = .tag, cases: TagCasing = .declared) =
    #externalMacro(module: "EncodingMacros", type: "TaggedCodableMacro")

/// Encodes the discriminator and payload in one keyed object. Coder key strategies must preserve distinct keys in that object.
@attached(extension, conformances: Codable, names: named(encode(to:)), named(init(from:))) public macro TaggedCodable(tag: StringCodingKey = .tag, cases: TagCasing = .declared) =
    #externalMacro(module: "EncodingMacros", type: "TaggedCodableMacro")

extension KeyedEncodingContainer {
    public mutating func encodeField<T: Encodable>(_ value: T, forKey key: Key) throws(EncodingError) { try EncodingError.converting(value, at: codingPath + [key]) { try encode(value, forKey: key) } }

    public mutating func encodeField<T: Encodable>(_ value: T?, forKey key: Key) throws(EncodingError) {
        try EncodingError.converting(value as Any, at: codingPath + [key]) { try encodeIfPresent(value, forKey: key) }
    }
}

extension KeyedDecodingContainer {
    public func decodeField<T: Decodable>(forKey key: Key, as _: T.Type = T.self) throws(DecodingError) -> T {
        try DecodingError.converting(at: codingPath + [key]) { try decode(T.self, forKey: key) }
    }

    public func decodeField<T: Decodable>(forKey key: Key, as _: T?.Type = T?.self) throws(DecodingError) -> T? {
        try DecodingError.converting(at: codingPath + [key]) { try decodeIfPresent(T.self, forKey: key) }
    }
}

extension Encoder {
    public func encodeTaggedPayload<Payload: Encodable>(_ payload: Payload, tag: StringCodingKey = .tag, excluding reserved: Set<String> = []) throws(EncodingError) {
        let state = TaggedPayloadState()
        let invalidShape = invalidPayload(payload, at: codingPath)
        let excluded = reserved.union([tag.stringValue])
        try EncodingError.converting(payload, at: codingPath) { try payload.encode(to: TaggedPayloadEncoder(base: self, tag: tag, reserved: excluded, state: state, invalidShape: invalidShape)) }
        try state.verify(invalidShape: invalidShape)
    }
}

extension Decoder {
    public func decodeTaggedPayload<Payload: Decodable>(_: Payload.Type = Payload.self, tag: StringCodingKey = .tag, excluding reserved: Set<String> = []) throws(DecodingError) -> Payload {
        let decoder = TaggedPayloadDecoder(base: self, tag: tag, reserved: reserved.union([tag.stringValue]))
        let payload = try DecodingError.converting(at: codingPath) { try Payload(from: decoder) }
        return switch decoder.shape {
        case .keyed: payload
        case .unopened: throw DecodingError.dataCorrupted(.init(codingPath: codingPath, debugDescription: "Unlabeled payload must decode from a keyed container"))
        }
    }
}

extension DecodingError {
    init(from error: any Error, at path: [any CodingKey]) { self = error as? Self ?? .dataCorrupted(.init(codingPath: path, debugDescription: "", underlyingError: error)) }

    public static func converting<Value: ~Copyable>(at path: [any CodingKey], _ body: () throws(any Error) -> Value) throws(Self) -> Value {
        do { return try body() } catch { throw .init(from: error, at: path) }
    }
}

extension DecodingError.Context {
    func isAt(_ path: [any CodingKey]) -> Bool { codingPath.elementsEqual(path) { found, expected in found.stringValue == expected.stringValue && found.intValue == expected.intValue } }
}

extension EncodingError {
    public static func converting<Value: ~Copyable>(_ value: Any, at path: [any CodingKey], _ body: () throws(any Error) -> Value) throws(Self) -> Value {
        do { return try body() } catch { throw error as? Self ?? .invalidValue(value, .init(codingPath: path, debugDescription: "", underlyingError: error)) }
    }
}
