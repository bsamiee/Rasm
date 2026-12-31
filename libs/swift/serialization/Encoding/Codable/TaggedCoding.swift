internal import Foundation
internal import MemberwiseInit

// --- [TYPES] ---------------------------------------------------------------------------

public enum TagCasing: Sendable {
    case declared
    case capitalized
}

@MemberwiseInit(.public) public struct StringCodingKey: CodingKey, CustomStringConvertible, ExpressibleByStringLiteral, Hashable, Sendable {
    fileprivate static let position: Self = "_0"
    fileprivate static let superclass: Self = "super"

    public let stringValue: String

    public init(stringLiteral text: String) { self.init(stringValue: text) }
    public init?(intValue _: Int) { nil }

    public var intValue: Int? { nil }
    public var description: String { stringValue }
}

@attached(extension, conformances: Encodable, names: named(encode(to:))) public macro TaggedEncodable(tag: String = "_tag", cases: TagCasing = .declared) =
    #externalMacro(module: "EncodingMacros", type: "TaggedCodableMacro")

@attached(extension, conformances: Decodable, names: named(init(from:))) public macro TaggedDecodable(tag: String = "_tag", cases: TagCasing = .declared) =
    #externalMacro(module: "EncodingMacros", type: "TaggedCodableMacro")

@attached(extension, conformances: Codable, names: named(encode(to:)), named(init(from:))) public macro TaggedCodable(tag: String = "_tag", cases: TagCasing = .declared) =
    #externalMacro(module: "EncodingMacros", type: "TaggedCodableMacro")

// --- [ENCODERS]

@MemberwiseInit(.fileprivate) private final class PayloadEncoder: Encoder {
    fileprivate let base: any Encoder
    fileprivate let reserved: Set<String>

    @Init(.ignore) private(set) var keys: Set<String> = []
    @Init(.ignore) private(set) var refusal: RefusedPayload<StringCodingKey>?

    var codingPath: [any CodingKey] { base.codingPath }
    var userInfo: [CodingUserInfoKey: Any] { base.userInfo }

    func container<Key: CodingKey>(keyedBy type: Key.Type) -> KeyedEncodingContainer<Key> { KeyedEncodingContainer(PayloadEncodingFields(base: base.container(keyedBy: type), encoder: self)) }

    func unkeyedContainer() -> any UnkeyedEncodingContainer {
        var fields = container(keyedBy: StringCodingKey.self)
        return fields.nestedUnkeyedContainer(forKey: .position)
    }

    func singleValueContainer() -> any SingleValueEncodingContainer {
        var fields = container(keyedBy: StringCodingKey.self)
        return fields.superEncoder(forKey: .position).singleValueContainer()
    }

    func encodeScalar(_ value: some Encodable) throws(any Error) {
        var fields = container(keyedBy: StringCodingKey.self)
        try fields.encode(value, forKey: .position)
    }

    func record(_ key: some CodingKey, at path: @autoclosure () -> [any CodingKey]) -> RefusedPayload<StringCodingKey>? {
        keys.insert(key.stringValue)
        let collision: RefusedPayload<StringCodingKey>? = reserved.contains(key.stringValue) ? refusal ?? RefusedPayload(refusing: key, at: path() + [key], userInfo: userInfo) : nil
        refusal = refusal ?? collision
        return collision
    }
}

private struct PayloadEncodingFields<Key: CodingKey>: KeyedEncodingContainerProtocol {
    var base: KeyedEncodingContainer<Key>
    let encoder: PayloadEncoder

    var codingPath: [any CodingKey] { base.codingPath }

    mutating func encodeNil(forKey key: Key) throws(any Error) { try base.encodeNil(forKey: unreserved(key)) }
    mutating func encode(_ value: Int128, forKey key: Key) throws(any Error) { try base.encode(value, forKey: unreserved(key)) }
    mutating func encode(_ value: UInt128, forKey key: Key) throws(any Error) { try base.encode(value, forKey: unreserved(key)) }
    mutating func encode<Value: Encodable>(_ value: Value, forKey key: Key) throws(any Error) { try base.encode(value, forKey: unreserved(key)) }

    mutating func nestedContainer<NestedKey: CodingKey>(keyedBy type: NestedKey.Type, forKey key: Key) -> KeyedEncodingContainer<NestedKey> {
        encoder.record(key, at: codingPath)?.container(keyedBy: type) ?? base.nestedContainer(keyedBy: type, forKey: key)
    }

    mutating func nestedUnkeyedContainer(forKey key: Key) -> any UnkeyedEncodingContainer { encoder.record(key, at: codingPath) ?? base.nestedUnkeyedContainer(forKey: key) }

    mutating func superEncoder() -> any Encoder { encoder.record(StringCodingKey.superclass, at: codingPath) ?? base.superEncoder() }
    mutating func superEncoder(forKey key: Key) -> any Encoder { encoder.record(key, at: codingPath) ?? base.superEncoder(forKey: key) }

    private func unreserved(_ key: Key) throws(EncodingError) -> Key {
        try encoder.record(key, at: codingPath)?.error.raise()
        return key
    }
}

private struct RefusedPayload<Key: CodingKey>: Encoder, SingleValueEncodingContainer, UnkeyedEncodingContainer, KeyedEncodingContainerProtocol {
    let error: EncodingError
    let codingPath: [any CodingKey]
    let userInfo: [CodingUserInfoKey: Any]

    var count: Int { 0 }

    func container<NestedKey: CodingKey>(keyedBy _: NestedKey.Type) -> KeyedEncodingContainer<NestedKey> {
        KeyedEncodingContainer(RefusedPayload<NestedKey>(error: error, codingPath: codingPath, userInfo: userInfo))
    }

    func singleValueContainer() -> any SingleValueEncodingContainer { self }
    func unkeyedContainer() -> any UnkeyedEncodingContainer { self }

    func encodeNil() throws(EncodingError) { throw error }
    func encode(_: Int128) throws(EncodingError) { throw error }
    func encode(_: UInt128) throws(EncodingError) { throw error }
    func encode<Value: Encodable>(_: Value) throws(EncodingError) { throw error }

    func nestedContainer<NestedKey: CodingKey>(keyedBy type: NestedKey.Type) -> KeyedEncodingContainer<NestedKey> { container(keyedBy: type) }
    func nestedUnkeyedContainer() -> any UnkeyedEncodingContainer { self }
    func superEncoder() -> any Encoder { self }

    func encodeNil(forKey _: Key) throws(EncodingError) { throw error }
    func encode(_: Int128, forKey _: Key) throws(EncodingError) { throw error }
    func encode(_: UInt128, forKey _: Key) throws(EncodingError) { throw error }
    func encode<Value: Encodable>(_: Value, forKey _: Key) throws(EncodingError) { throw error }

    func nestedContainer<NestedKey: CodingKey>(keyedBy type: NestedKey.Type, forKey _: Key) -> KeyedEncodingContainer<NestedKey> { container(keyedBy: type) }
    func nestedUnkeyedContainer(forKey _: Key) -> any UnkeyedEncodingContainer { self }
    func superEncoder(forKey _: Key) -> any Encoder { self }
}

extension RefusedPayload {
    init(refusing key: some CodingKey, at codingPath: [any CodingKey], userInfo: [CodingUserInfoKey: Any]) {
        let context = EncodingError.Context(codingPath: codingPath, debugDescription: "The case around this payload writes key '\(key.stringValue)' itself")
        self.init(error: .invalidValue(key.stringValue, context), codingPath: codingPath, userInfo: userInfo)
    }
}

// --- [DECODERS]

private struct PayloadDecoder: Decoder {
    let base: any Decoder
    let reserved: Set<String>
    let didQuery: (String) -> Void

    var codingPath: [any CodingKey] { base.codingPath }
    var userInfo: [CodingUserInfoKey: Any] { base.userInfo }

    func container<Key: CodingKey>(keyedBy type: Key.Type) throws(any Error) -> KeyedDecodingContainer<Key> {
        KeyedDecodingContainer(PayloadDecodingFields(base: try base.container(keyedBy: type), decoder: self))
    }

    func unkeyedContainer() throws(any Error) -> any UnkeyedDecodingContainer { try container(keyedBy: StringCodingKey.self).nestedUnkeyedContainer(forKey: .position) }
    func singleValueContainer() throws(any Error) -> any SingleValueDecodingContainer { try container(keyedBy: StringCodingKey.self).superDecoder(forKey: .position).singleValueContainer() }

    func admits(_ key: some CodingKey) -> Bool { !reserved.contains(key.stringValue) }
}

private struct PayloadDecodingFields<Key: CodingKey>: KeyedDecodingAdapter {
    let base: KeyedDecodingContainer<Key>
    let decoder: PayloadDecoder

    var allKeys: [Key] { base.allKeys.filter(decoder.admits) }

    func contains(_ key: Key) -> Bool {
        decoder.didQuery(key.stringValue)
        return decoder.admits(key) && base.contains(key)
    }

    func prepareKey(_ key: Key) throws(DecodingError) -> Key { try read(key) }

    func superDecoder() throws(any Error) -> any Decoder {
        _ = try read(StringCodingKey.superclass)
        return try base.superDecoder()
    }

    private func read<Requested: CodingKey>(_ key: Requested) throws(DecodingError) -> Requested {
        decoder.didQuery(key.stringValue)
        try DecodingError.require(decoder.admits(key), .keyNotFound(key, .init(codingPath: codingPath, debugDescription: "Key '\(key.stringValue)' belongs to the case around this payload")))
        return key
    }
}

private struct IgnoredValue: Decodable { init(from _: any Decoder) {} }

// --- [OPERATIONS] ----------------------------------------------------------------------

private func isFoundationScalar(_ type: Any.Type) -> Bool { type == Date.self || type == Data.self || type == URL.self || type == Decimal.self }

extension Encoder {
    @discardableResult public func encodePayload<Value: Encodable>(_ payload: Value, besides reserved: Set<String> = []) throws(any Error) -> Set<String> {
        let encoder = PayloadEncoder(base: self, reserved: reserved)
        let attempt = Result { try isFoundationScalar(Value.self) ? encoder.encodeScalar(payload) : payload.encode(to: encoder) }
        try encoder.refusal?.error.raise()
        try attempt.get()
        return encoder.keys
    }
}

extension Decoder {
    public func decodePayload<Value: Decodable>(_ type: Value.Type = Value.self, besides reserved: Set<String> = []) throws(any Error) -> Value { try decodePayload(type, besides: reserved) { _ in } }

    func decodePayload<Value: Decodable>(_ type: Value.Type, besides reserved: Set<String>, didQuery: @escaping (String) -> Void) throws(any Error) -> Value {
        let decoder = PayloadDecoder(base: self, reserved: reserved, didQuery: didQuery)
        return try isFoundationScalar(type) ? decoder.container(keyedBy: StringCodingKey.self).decode(type, forKey: .position) : type.init(from: decoder)
    }

    func objectKeys() throws(any Error) -> Set<String> {
        switch self {
        case let payload as PayloadDecoder: try payload.base.objectKeys().subtracting(payload.reserved)
        default: try Set(singleValueContainer().decode([String: IgnoredValue].self).keys)
        }
    }
}
