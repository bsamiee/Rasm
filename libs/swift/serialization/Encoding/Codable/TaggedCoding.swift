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

// --- [ENCODERS] ------------------------------------------------------------------------

@MemberwiseInit(.fileprivate) private final class PayloadEncoder: Encoder {
    fileprivate let base: any Encoder
    fileprivate let reserved: Set<String>

    @Init(.ignore) var keys: Set<String> = []
    @Init(.ignore) var refusal: RefusedPayload<StringCodingKey>?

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
        record(key)?.container(keyedBy: type) ?? base.nestedContainer(keyedBy: type, forKey: key)
    }

    mutating func nestedUnkeyedContainer(forKey key: Key) -> any UnkeyedEncodingContainer { record(key) ?? base.nestedUnkeyedContainer(forKey: key) }

    mutating func superEncoder() -> any Encoder { record(StringCodingKey.superclass) ?? base.superEncoder() }
    mutating func superEncoder(forKey key: Key) -> any Encoder { record(key) ?? base.superEncoder(forKey: key) }

    private func unreserved(_ key: Key) throws(EncodingError) -> Key {
        try record(key)?.error.raise()
        return key
    }

    private func record(_ key: some CodingKey) -> RefusedPayload<StringCodingKey>? {
        let name = key.stringValue
        switch (encoder.reserved.contains(name), encoder.refusal) {
        case (false, _):
            encoder.keys.insert(name)
            return nil
        case (true, let refusal?): return refusal
        case (true, nil):
            let context = EncodingError.Context(codingPath: codingPath + [key], debugDescription: "The case around this payload writes key '\(name)' itself")
            encoder.refusal = RefusedPayload(error: .invalidValue(name, context), userInfo: encoder.userInfo)
            return encoder.refusal
        }
    }
}

private struct RefusedPayload<Key: CodingKey>: Encoder, SingleValueEncodingContainer, UnkeyedEncodingContainer, KeyedEncodingContainerProtocol {
    let error: EncodingError
    let userInfo: [CodingUserInfoKey: Any]

    var codingPath: [any CodingKey] { error.codingPath }
    var count: Int { 0 }

    func container<NestedKey: CodingKey>(keyedBy _: NestedKey.Type) -> KeyedEncodingContainer<NestedKey> { KeyedEncodingContainer(RefusedPayload<NestedKey>(error: error, userInfo: userInfo)) }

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

// --- [DECODERS] ------------------------------------------------------------------------

struct PayloadDecoder: Decoder {
    let base: any Decoder
    let reserved: Set<String>
    let didQuery: (String) -> Void

    var codingPath: [any CodingKey] { base.codingPath }
    var userInfo: [CodingUserInfoKey: Any] { base.userInfo }

    func decode<Value: Decodable>(_ type: Value.Type) throws(any Error) -> Value {
        try isFoundationScalar(type) ? container(keyedBy: StringCodingKey.self).decode(type, forKey: .position) : type.init(from: self)
    }

    func container<Key: CodingKey>(keyedBy type: Key.Type) throws(any Error) -> KeyedDecodingContainer<Key> { try observing(base.container(keyedBy: type)) }

    func unkeyedContainer() throws(any Error) -> any UnkeyedDecodingContainer { try container(keyedBy: StringCodingKey.self).nestedUnkeyedContainer(forKey: .position) }
    func singleValueContainer() throws(any Error) -> any SingleValueDecodingContainer { try container(keyedBy: StringCodingKey.self).superDecoder(forKey: .position).singleValueContainer() }

    func observing<Key>(_ fields: KeyedDecodingContainer<Key>) -> KeyedDecodingContainer<Key> { KeyedDecodingContainer(PayloadDecodingFields(base: fields, reserved: reserved, didQuery: didQuery)) }
}

private struct PayloadDecodingFields<Key: CodingKey>: KeyedDecodingAdapter {
    let base: KeyedDecodingContainer<Key>
    let reserved: Set<String>
    let didQuery: (String) -> Void

    var allKeys: [Key] { reserved.isEmpty ? base.allKeys : base.allKeys.filter { !reserved.contains($0.stringValue) } }

    func contains(_ key: Key) -> Bool { query(key) && base.contains(key) }

    func superDecoder() throws(any Error) -> any Decoder {
        _ = try prepareKey(StringCodingKey.superclass)
        return try base.superDecoder()
    }

    func prepareKey<Requested: CodingKey>(_ key: Requested) throws(DecodingError) -> Requested {
        try DecodingError.require(query(key), .keyNotFound(key, .init(codingPath: codingPath, debugDescription: "Key '\(key.stringValue)' belongs to the case around this payload")))
        return key
    }

    private func query(_ key: some CodingKey) -> Bool {
        let name = key.stringValue
        didQuery(name)
        return !reserved.contains(name)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

private func isFoundationScalar(_ type: Any.Type) -> Bool { type == Date.self || type == Data.self || type == URL.self || type == Decimal.self }

extension Encoder {
    @discardableResult public func encodePayload<Value: Encodable>(_ payload: Value, besides reserved: Set<String> = []) throws(any Error) -> Set<String> {
        try encodePayload(besides: reserved) { encoder in
            var fields = isFoundationScalar(Value.self) ? encoder.container(keyedBy: StringCodingKey.self) : nil
            try fields?.encode(payload, forKey: .position) ?? payload.encode(to: encoder)
        }
    }

    func encodePayload(besides reserved: Set<String> = [], writing write: (any Encoder) throws(any Error) -> Void) throws(any Error) -> Set<String> {
        let encoder = PayloadEncoder(base: self, reserved: reserved)
        let attempt = Result { try write(encoder) }
        try encoder.refusal?.error.raise()
        try attempt.get()
        return encoder.keys
    }
}

extension Decoder {
    public func decodePayload<Value: Decodable>(_ type: Value.Type = Value.self, besides reserved: Set<String> = [], didQuery: @escaping (String) -> Void = { _ in }) throws(any Error) -> Value {
        try PayloadDecoder(base: self, reserved: reserved, didQuery: didQuery).decode(type)
    }
}
