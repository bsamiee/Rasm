internal import Foundation
internal import MemberwiseInit

// --- [TYPES] ---------------------------------------------------------------------------

public enum TagCasing: Sendable {
    case declared
    case capitalized
}

@MemberwiseInit(.public) public struct StringCodingKey: CodingKey, CustomStringConvertible, ExpressibleByStringLiteral, Hashable, Sendable {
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

@attached(extension, conformances: Codable, names: named(CodingKeys), named(encode(to:)), named(init(from:))) public macro DefaultedCodable() = #externalMacro(module: "EncodingMacros", type: "DefaultedCodableMacro")

// --- [ENCODERS]

private final class PayloadRecord {
    var keys: Set<String> = []
    var refusal: EncodingError?
}

private struct PayloadEncoder: Encoder {
    let base: any Encoder
    let position: StringCodingKey
    let reserved: Set<String>
    let record: PayloadRecord

    var codingPath: [any CodingKey] { base.codingPath }
    var userInfo: [CodingUserInfoKey: Any] { base.userInfo }

    func container<Key: CodingKey>(keyedBy type: Key.Type) -> KeyedEncodingContainer<Key> { KeyedEncodingContainer(PayloadEncodingFields(base: base.container(keyedBy: type), encoder: self)) }

    func unkeyedContainer() -> any UnkeyedEncodingContainer {
        record.keys.insert(position.stringValue)
        var fields = base.container(keyedBy: StringCodingKey.self)
        return fields.nestedUnkeyedContainer(forKey: position)
    }

    func singleValueContainer() -> any SingleValueEncodingContainer {
        record.keys.insert(position.stringValue)
        var fields = base.container(keyedBy: StringCodingKey.self)
        return fields.superEncoder(forKey: position).singleValueContainer()
    }
}

private struct PayloadEncodingFields<Key: CodingKey>: KeyedEncodingContainerProtocol {
    var base: KeyedEncodingContainer<Key>
    let encoder: PayloadEncoder

    var codingPath: [any CodingKey] { base.codingPath }

    private func refusal(of key: String) -> EncodingError? {
        encoder.record.keys.insert(key)
        return encoder.reserved.contains(key) ? .invalidValue(key, .init(codingPath: codingPath + [StringCodingKey(stringValue: key)], debugDescription: "The case around this payload writes key '\(key)' itself")) : nil
    }

    private func unreserved(_ key: Key) throws(any Error) -> Key {
        switch refusal(of: key.stringValue) {
        case let error?: throw error
        case nil: key
        }
    }

    private func discarding(_ key: String) -> (any Encoder)? {
        refusal(of: key).map { error in
            encoder.record.refusal = encoder.record.refusal ?? error
            var fields = encoder.base.container(keyedBy: StringCodingKey.self)
            return fields.superEncoder(forKey: encoder.position)
        }
    }

    mutating func encodeNil(forKey key: Key) throws(any Error) { try base.encodeNil(forKey: unreserved(key)) }
    mutating func encode(_ value: Int128, forKey key: Key) throws(any Error) { try base.encode(value, forKey: unreserved(key)) }
    mutating func encode(_ value: UInt128, forKey key: Key) throws(any Error) { try base.encode(value, forKey: unreserved(key)) }
    mutating func encode<Value: Encodable>(_ value: Value, forKey key: Key) throws(any Error) { try base.encode(value, forKey: unreserved(key)) }

    mutating func nestedContainer<NestedKey: CodingKey>(keyedBy type: NestedKey.Type, forKey key: Key) -> KeyedEncodingContainer<NestedKey> {
        discarding(key.stringValue)?.container(keyedBy: type) ?? base.nestedContainer(keyedBy: type, forKey: key)
    }

    mutating func nestedUnkeyedContainer(forKey key: Key) -> any UnkeyedEncodingContainer {
        discarding(key.stringValue)?.unkeyedContainer() ?? base.nestedUnkeyedContainer(forKey: key)
    }

    mutating func superEncoder() -> any Encoder { discarding("super") ?? base.superEncoder() }
    mutating func superEncoder(forKey key: Key) -> any Encoder { discarding(key.stringValue) ?? base.superEncoder(forKey: key) }
}

// --- [DECODERS]

struct PayloadDecoder: Decoder {
    let base: any Decoder
    let position: StringCodingKey
    let reserved: Set<String>
    let didRead: (String) -> Void

    var codingPath: [any CodingKey] { base.codingPath }
    var userInfo: [CodingUserInfoKey: Any] { base.userInfo }

    func container<Key: CodingKey>(keyedBy type: Key.Type) throws(any Error) -> KeyedDecodingContainer<Key> {
        KeyedDecodingContainer(PayloadDecodingFields(base: try base.container(keyedBy: type), reserved: reserved, didRead: didRead))
    }

    func unkeyedContainer() throws(any Error) -> any UnkeyedDecodingContainer {
        didRead(position.stringValue)
        return try base.container(keyedBy: StringCodingKey.self).nestedUnkeyedContainer(forKey: position)
    }

    func singleValueContainer() throws(any Error) -> any SingleValueDecodingContainer {
        didRead(position.stringValue)
        return try base.container(keyedBy: StringCodingKey.self).superDecoder(forKey: position).singleValueContainer()
    }
}

private struct PayloadDecodingFields<Key: CodingKey>: KeyedDecodingAdapter {
    let base: KeyedDecodingContainer<Key>
    let reserved: Set<String>
    let didRead: (String) -> Void

    var allKeys: [Key] { base.allKeys.filter { !reserved.contains($0.stringValue) } }

    func contains(_ key: Key) -> Bool {
        didRead(key.stringValue)
        return !reserved.contains(key.stringValue) && base.contains(key)
    }

    func prepareKey(_ key: Key) throws(any Error) -> Key {
        didRead(key.stringValue)
        return switch reserved.contains(key.stringValue) {
        case false: key
        case true: throw DecodingError.keyNotFound(key, .init(codingPath: codingPath, debugDescription: "Key '\(key.stringValue)' belongs to the case around this payload"))
        }
    }
}

private struct IgnoredValue: Decodable { init(from _: any Decoder) {} }

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Encoder {
    @discardableResult public func encodePayload(_ payload: some Encodable, besides reserved: Set<String> = []) throws(any Error) -> Set<String> {
        let (position, record): (StringCodingKey, _) = ("_0", PayloadRecord())
        switch payload {
        case is Date, is Data, is URL, is Decimal:
            var fields = container(keyedBy: StringCodingKey.self)
            try fields.encode(payload, forKey: position)
            return [position.stringValue]
        default: try payload.encode(to: PayloadEncoder(base: self, position: position, reserved: reserved, record: record))
        }
        switch record.refusal {
        case let refusal?: throw refusal
        case nil: return record.keys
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

    public func decodePayload<Value: Decodable>(_ type: Value.Type = Value.self, besides reserved: Set<String> = []) throws(any Error) -> Value {
        try decodePayload(type, besides: reserved) { _ in }
    }

    func decodePayload<Value: Decodable>(_ type: Value.Type, besides reserved: Set<String>, didRead: @escaping (String) -> Void) throws(any Error) -> Value {
        let position: StringCodingKey = "_0"
        switch type {
        case is Date.Type, is Data.Type, is URL.Type, is Decimal.Type:
            didRead(position.stringValue)
            return try container(keyedBy: StringCodingKey.self).decode(type, forKey: position)
        default: return try Value(from: PayloadDecoder(base: self, position: position, reserved: reserved, didRead: didRead))
        }
    }
}
