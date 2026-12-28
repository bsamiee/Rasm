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

@attached(extension, conformances: Codable, names: named(CodingKeys), named(encode(to:)), named(init(from:))) public macro DefaultedCodable() =
    #externalMacro(module: "EncodingMacros", type: "DefaultedCodableMacro")

// --- [ENCODERS]

private final class PayloadRecord {
    var keys: Set<String> = []
    var refusal: EncodingError?
}

private struct PayloadEncoder: Encoder {
    let base: any Encoder
    let reserved: Set<String>
    let record = PayloadRecord()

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

    private func refusal(of key: Key) -> EncodingError? {
        encoder.record.keys.insert(key.stringValue)
        return encoder.reserved.contains(key.stringValue)
            ? .invalidValue(key.stringValue, .init(codingPath: codingPath + [key], debugDescription: "The case around this payload writes key '\(key.stringValue)' itself")) : nil
    }

    private func unreserved(_ key: Key) throws(EncodingError) -> Key {
        switch refusal(of: key) {
        case let error?: throw error
        case nil: key
        }
    }

    private func discarding(_ key: Key) -> (any Encoder)? {
        refusal(of: key).map { error in
            encoder.record.refusal = encoder.record.refusal ?? error
            return RefusedPayload(error: error, codingPath: codingPath + [key], userInfo: encoder.userInfo)
        }
    }

    mutating func encodeNil(forKey key: Key) throws(any Error) { try base.encodeNil(forKey: unreserved(key)) }
    mutating func encode(_ value: Int128, forKey key: Key) throws(any Error) { try base.encode(value, forKey: unreserved(key)) }
    mutating func encode(_ value: UInt128, forKey key: Key) throws(any Error) { try base.encode(value, forKey: unreserved(key)) }
    mutating func encode<Value: Encodable>(_ value: Value, forKey key: Key) throws(any Error) { try base.encode(value, forKey: unreserved(key)) }

    mutating func nestedContainer<NestedKey: CodingKey>(keyedBy type: NestedKey.Type, forKey key: Key) -> KeyedEncodingContainer<NestedKey> {
        discarding(key)?.container(keyedBy: type) ?? base.nestedContainer(keyedBy: type, forKey: key)
    }

    mutating func nestedUnkeyedContainer(forKey key: Key) -> any UnkeyedEncodingContainer { discarding(key)?.unkeyedContainer() ?? base.nestedUnkeyedContainer(forKey: key) }

    mutating func superEncoder() -> any Encoder {
        var fields = encoder.container(keyedBy: StringCodingKey.self)
        return fields.superEncoder(forKey: .superclass)
    }

    mutating func superEncoder(forKey key: Key) -> any Encoder { discarding(key) ?? base.superEncoder(forKey: key) }
}

private struct RefusedPayload: Encoder, SingleValueEncodingContainer, UnkeyedEncodingContainer {
    let error: EncodingError
    let codingPath: [any CodingKey]
    let userInfo: [CodingUserInfoKey: Any]

    var count: Int { 0 }

    func container<Key: CodingKey>(keyedBy _: Key.Type) -> KeyedEncodingContainer<Key> { KeyedEncodingContainer(Fields<Key>(payload: self)) }
    func singleValueContainer() -> any SingleValueEncodingContainer { self }
    func unkeyedContainer() -> any UnkeyedEncodingContainer { self }
    func encodeNil() throws(EncodingError) { throw error }
    func encode(_: Int128) throws(EncodingError) { throw error }
    func encode(_: UInt128) throws(EncodingError) { throw error }
    func encode<Value: Encodable>(_: Value) throws(EncodingError) { throw error }
    func nestedContainer<Key: CodingKey>(keyedBy type: Key.Type) -> KeyedEncodingContainer<Key> { container(keyedBy: type) }
    func nestedUnkeyedContainer() -> any UnkeyedEncodingContainer { self }
    func superEncoder() -> any Encoder { self }

    private struct Fields<Key: CodingKey>: KeyedEncodingContainerProtocol {
        let payload: RefusedPayload

        var codingPath: [any CodingKey] { payload.codingPath }

        func encodeNil(forKey _: Key) throws(EncodingError) { throw payload.error }
        func encode(_: Int128, forKey _: Key) throws(EncodingError) { throw payload.error }
        func encode(_: UInt128, forKey _: Key) throws(EncodingError) { throw payload.error }
        func encode<Value: Encodable>(_: Value, forKey _: Key) throws(EncodingError) { throw payload.error }
        func nestedContainer<NestedKey: CodingKey>(keyedBy type: NestedKey.Type, forKey _: Key) -> KeyedEncodingContainer<NestedKey> { payload.container(keyedBy: type) }
        func nestedUnkeyedContainer(forKey _: Key) -> any UnkeyedEncodingContainer { payload }
        func superEncoder() -> any Encoder { payload }
        func superEncoder(forKey _: Key) -> any Encoder { payload }
    }
}

// --- [DECODERS]

private struct PayloadDecoder: Decoder {
    let base: any Decoder
    let reserved: Set<String>
    let didRead: (String) -> Void

    var codingPath: [any CodingKey] { base.codingPath }
    var userInfo: [CodingUserInfoKey: Any] { base.userInfo }

    func container<Key: CodingKey>(keyedBy type: Key.Type) throws(any Error) -> KeyedDecodingContainer<Key> {
        KeyedDecodingContainer(PayloadDecodingFields(base: try base.container(keyedBy: type), decoder: self))
    }

    func unkeyedContainer() throws(any Error) -> any UnkeyedDecodingContainer { try container(keyedBy: StringCodingKey.self).nestedUnkeyedContainer(forKey: .position) }

    func singleValueContainer() throws(any Error) -> any SingleValueDecodingContainer { try container(keyedBy: StringCodingKey.self).superDecoder(forKey: .position).singleValueContainer() }
}

private struct PayloadDecodingFields<Key: CodingKey>: KeyedDecodingAdapter {
    let base: KeyedDecodingContainer<Key>
    let decoder: PayloadDecoder

    var allKeys: [Key] { base.allKeys.filter { !decoder.reserved.contains($0.stringValue) } }

    private func admits(_ key: Key) -> Bool {
        decoder.didRead(key.stringValue)
        return !decoder.reserved.contains(key.stringValue)
    }

    func contains(_ key: Key) -> Bool { admits(key) && base.contains(key) }

    func prepareKey(_ key: Key) throws(DecodingError) -> Key {
        switch admits(key) {
        case true: key
        case false: throw .keyNotFound(key, .init(codingPath: codingPath, debugDescription: "Key '\(key.stringValue)' belongs to the case around this payload"))
        }
    }

    func superDecoder() throws(any Error) -> any Decoder { try decoder.container(keyedBy: StringCodingKey.self).superDecoder(forKey: .superclass) }
}

private struct IgnoredValue: Decodable { init(from _: any Decoder) {} }

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Encoder {
    @discardableResult public func encodePayload(_ payload: some Encodable, besides reserved: Set<String> = []) throws(any Error) -> Set<String> {
        let encoder = PayloadEncoder(base: self, reserved: reserved)
        switch payload {
        case is Date, is Data, is URL, is Decimal:
            var fields = encoder.container(keyedBy: StringCodingKey.self)
            try fields.encode(payload, forKey: .position)
        default: try payload.encode(to: encoder)
        }
        switch encoder.record.refusal {
        case let refusal?: throw refusal
        case nil: return encoder.record.keys
        }
    }
}

extension Decoder {
    func objectKeys() throws(any Error) -> Set<String> {
        switch self {
        case let payload as PayloadDecoder: try payload.base.objectKeys().subtracting(payload.reserved)
        default: try Set(singleValueContainer().decode([String: IgnoredValue].self).keys)
        }
    }

    public func decodePayload<Value: Decodable>(_ type: Value.Type = Value.self, besides reserved: Set<String> = []) throws(any Error) -> Value { try decodePayload(type, besides: reserved) { _ in } }

    func decodePayload<Value: Decodable>(_ type: Value.Type, besides reserved: Set<String>, didRead: @escaping (String) -> Void) throws(any Error) -> Value {
        let decoder = PayloadDecoder(base: self, reserved: reserved, didRead: didRead)
        return switch type {
        case is Date.Type, is Data.Type, is URL.Type, is Decimal.Type: try decoder.container(keyedBy: StringCodingKey.self).decode(type, forKey: .position)
        default: try Value(from: decoder)
        }
    }
}
