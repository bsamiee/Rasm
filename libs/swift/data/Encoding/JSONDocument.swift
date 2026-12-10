// --- [MODELS] --------------------------------------------------------------------------

public struct JSONDocument<Known: Codable & Sendable>: Codable, Sendable {
    public let fields: [String: JSONValue]
    public var known: Known
    private let wireKeyMap: [String: String]

    public init(fields: [String: JSONValue], known: Known) {
        self.fields = fields
        self.known = known
        wireKeyMap = [:]
    }

    private init(fields: [String: JSONValue], known: Known, wireKeyMap: [String: String]) {
        self.fields = fields
        self.known = known
        self.wireKeyMap = wireKeyMap
    }

    public init(from decoder: any Decoder) throws {
        let raw = try decoder.singleValueContainer().decode([String: JSONValue].self)
        let sink = WireKeySink(rawKeys: Set(raw.keys))
        fields = raw
        known = try Known(from: TrackedDecoder(base: decoder, sink: sink))
        wireKeyMap = sink.map
    }

    public func replacingKnown(_ known: Known) -> Self {
        Self(fields: fields, known: known, wireKeyMap: wireKeyMap)
    }

    public func encode(to encoder: any Encoder) throws {
        let sink = KeySink()
        try known.encode(to: KnownKeyEncoder(sink: sink, codingPath: encoder.codingPath, userInfo: encoder.userInfo, capturesRootKeys: true))
        let owned = Set(sink.keys).union(sink.keys.compactMap { key in wireKeyMap[key] })
        try fields.filter { key, _ in !owned.contains(key) }.encode(to: encoder)
        try known.encode(to: encoder)
    }
}

private struct WireLookupKey: CodingKey {
    let stringValue: String
    var intValue: Int? { nil }

    init(_ stringValue: String) { self.stringValue = stringValue }
    init?(stringValue: String) { self.stringValue = stringValue }
    init?(intValue _: Int) { nil }
}

private final class WireKeySink {
    let rawKeys: Set<String>
    var map: [String: String] = [:]

    init(rawKeys: Set<String>) {
        self.rawKeys = rawKeys
    }

    func record<Key: CodingKey>(_ key: Key, in base: KeyedDecodingContainer<Key>, lookup: KeyedDecodingContainer<WireLookupKey>) {
        let keyName = key.stringValue
        guard map[keyName] == nil, !rawKeys.contains(keyName), base.contains(key) else { return }
        if let raw = rawKeys.first(where: { candidate in !lookup.contains(WireLookupKey(candidate)) && fromSnakeCase(candidate) == keyName }) {
            map[keyName] = raw
        }
    }
}

private func fromSnakeCase(_ key: String) -> String {
    guard !key.isEmpty, let first = key.firstIndex(where: { ch in ch != "_" }), let last = key.lastIndex(where: { ch in ch != "_" }) else {
        return key
    }
    let leading = key[..<first]
    let trailing = key[key.index(after: last)...]
    let words = key[first...last].split(separator: "_", omittingEmptySubsequences: true)
    let camel =
        if let head = words.first {
            String(head) + words.dropFirst().map { word in word.prefix(1).uppercased() + word.dropFirst() }.joined()
        } else {
            ""
        }
    return String(leading) + camel + String(trailing)
}

private struct TrackedDecoder: Decoder {
    let base: any Decoder
    let sink: WireKeySink

    var codingPath: [any CodingKey] { base.codingPath }
    var userInfo: [CodingUserInfoKey: Any] { base.userInfo }

    func container<Key: CodingKey>(keyedBy type: Key.Type) throws -> KeyedDecodingContainer<Key> {
        KeyedDecodingContainer(
            TrackedKeyedDecodingContainer(
                base: try base.container(keyedBy: type),
                lookup: try base.container(keyedBy: WireLookupKey.self),
                sink: sink,
            )
        )
    }

    func unkeyedContainer() throws -> any UnkeyedDecodingContainer {
        try base.unkeyedContainer()
    }

    func singleValueContainer() throws -> any SingleValueDecodingContainer {
        try base.singleValueContainer()
    }
}

private struct TrackedKeyedDecodingContainer<Key: CodingKey>: KeyedDecodingContainerProtocol {
    let base: KeyedDecodingContainer<Key>
    let lookup: KeyedDecodingContainer<WireLookupKey>
    let sink: WireKeySink

    var codingPath: [any CodingKey] { base.codingPath }
    var allKeys: [Key] { base.allKeys }

    private func tracked(_ key: Key) -> Key {
        sink.record(key, in: base, lookup: lookup)
        return key
    }

    func contains(_ key: Key) -> Bool { base.contains(tracked(key)) }
    func decodeNil(forKey key: Key) throws -> Bool { try base.decodeNil(forKey: tracked(key)) }
    func decode(_ type: Bool.Type, forKey key: Key) throws -> Bool { try base.decode(type, forKey: tracked(key)) }
    func decode(_ type: String.Type, forKey key: Key) throws -> String { try base.decode(type, forKey: tracked(key)) }
    func decode(_ type: Double.Type, forKey key: Key) throws -> Double { try base.decode(type, forKey: tracked(key)) }
    func decode(_ type: Float.Type, forKey key: Key) throws -> Float { try base.decode(type, forKey: tracked(key)) }
    func decode(_ type: Int.Type, forKey key: Key) throws -> Int { try base.decode(type, forKey: tracked(key)) }
    func decode(_ type: Int8.Type, forKey key: Key) throws -> Int8 { try base.decode(type, forKey: tracked(key)) }
    func decode(_ type: Int16.Type, forKey key: Key) throws -> Int16 { try base.decode(type, forKey: tracked(key)) }
    func decode(_ type: Int32.Type, forKey key: Key) throws -> Int32 { try base.decode(type, forKey: tracked(key)) }
    func decode(_ type: Int64.Type, forKey key: Key) throws -> Int64 { try base.decode(type, forKey: tracked(key)) }
    func decode(_ type: Int128.Type, forKey key: Key) throws -> Int128 { try base.decode(type, forKey: tracked(key)) }
    func decode(_ type: UInt.Type, forKey key: Key) throws -> UInt { try base.decode(type, forKey: tracked(key)) }
    func decode(_ type: UInt8.Type, forKey key: Key) throws -> UInt8 { try base.decode(type, forKey: tracked(key)) }
    func decode(_ type: UInt16.Type, forKey key: Key) throws -> UInt16 { try base.decode(type, forKey: tracked(key)) }
    func decode(_ type: UInt32.Type, forKey key: Key) throws -> UInt32 { try base.decode(type, forKey: tracked(key)) }
    func decode(_ type: UInt64.Type, forKey key: Key) throws -> UInt64 { try base.decode(type, forKey: tracked(key)) }
    func decode(_ type: UInt128.Type, forKey key: Key) throws -> UInt128 { try base.decode(type, forKey: tracked(key)) }
    func decode<T: Decodable>(_ type: T.Type, forKey key: Key) throws -> T { try base.decode(type, forKey: tracked(key)) }

    func decodeIfPresent(_ type: Bool.Type, forKey key: Key) throws -> Bool? { try base.decodeIfPresent(type, forKey: tracked(key)) }
    func decodeIfPresent(_ type: String.Type, forKey key: Key) throws -> String? { try base.decodeIfPresent(type, forKey: tracked(key)) }
    func decodeIfPresent(_ type: Double.Type, forKey key: Key) throws -> Double? { try base.decodeIfPresent(type, forKey: tracked(key)) }
    func decodeIfPresent(_ type: Float.Type, forKey key: Key) throws -> Float? { try base.decodeIfPresent(type, forKey: tracked(key)) }
    func decodeIfPresent(_ type: Int.Type, forKey key: Key) throws -> Int? { try base.decodeIfPresent(type, forKey: tracked(key)) }
    func decodeIfPresent(_ type: Int8.Type, forKey key: Key) throws -> Int8? { try base.decodeIfPresent(type, forKey: tracked(key)) }
    func decodeIfPresent(_ type: Int16.Type, forKey key: Key) throws -> Int16? { try base.decodeIfPresent(type, forKey: tracked(key)) }
    func decodeIfPresent(_ type: Int32.Type, forKey key: Key) throws -> Int32? { try base.decodeIfPresent(type, forKey: tracked(key)) }
    func decodeIfPresent(_ type: Int64.Type, forKey key: Key) throws -> Int64? { try base.decodeIfPresent(type, forKey: tracked(key)) }
    func decodeIfPresent(_ type: Int128.Type, forKey key: Key) throws -> Int128? { try base.decodeIfPresent(type, forKey: tracked(key)) }
    func decodeIfPresent(_ type: UInt.Type, forKey key: Key) throws -> UInt? { try base.decodeIfPresent(type, forKey: tracked(key)) }
    func decodeIfPresent(_ type: UInt8.Type, forKey key: Key) throws -> UInt8? { try base.decodeIfPresent(type, forKey: tracked(key)) }
    func decodeIfPresent(_ type: UInt16.Type, forKey key: Key) throws -> UInt16? { try base.decodeIfPresent(type, forKey: tracked(key)) }
    func decodeIfPresent(_ type: UInt32.Type, forKey key: Key) throws -> UInt32? { try base.decodeIfPresent(type, forKey: tracked(key)) }
    func decodeIfPresent(_ type: UInt64.Type, forKey key: Key) throws -> UInt64? { try base.decodeIfPresent(type, forKey: tracked(key)) }
    func decodeIfPresent(_ type: UInt128.Type, forKey key: Key) throws -> UInt128? { try base.decodeIfPresent(type, forKey: tracked(key)) }
    func decodeIfPresent<T: Decodable>(_ type: T.Type, forKey key: Key) throws -> T? { try base.decodeIfPresent(type, forKey: tracked(key)) }

    func nestedContainer<NestedKey: CodingKey>(keyedBy type: NestedKey.Type, forKey key: Key) throws -> KeyedDecodingContainer<NestedKey> {
        try base.nestedContainer(keyedBy: type, forKey: tracked(key))
    }

    func nestedUnkeyedContainer(forKey key: Key) throws -> any UnkeyedDecodingContainer {
        try base.nestedUnkeyedContainer(forKey: tracked(key))
    }

    func superDecoder() throws -> any Decoder { try base.superDecoder() }
    func superDecoder(forKey key: Key) throws -> any Decoder { try base.superDecoder(forKey: tracked(key)) }
}

private final class KeySink {
    var keys: Set<String> = []
}

private struct KnownKeyEncoder: Encoder {
    let sink: KeySink
    let codingPath: [any CodingKey]
    let userInfo: [CodingUserInfoKey: Any]
    let capturesRootKeys: Bool

    func container<Key: CodingKey>(keyedBy _: Key.Type) -> KeyedEncodingContainer<Key> {
        KeyedEncodingContainer(KnownKeyContainer(sink: sink, codingPath: codingPath, userInfo: userInfo, capturesRootKeys: capturesRootKeys))
    }

    func unkeyedContainer() -> any UnkeyedEncodingContainer {
        KnownUnkeyedContainer(sink: sink, codingPath: codingPath, userInfo: userInfo)
    }

    func singleValueContainer() -> any SingleValueEncodingContainer {
        KnownSingleContainer(codingPath: codingPath)
    }
}

private struct KnownKeyContainer<Key: CodingKey>: KeyedEncodingContainerProtocol {
    let sink: KeySink
    let codingPath: [any CodingKey]
    let userInfo: [CodingUserInfoKey: Any]
    let capturesRootKeys: Bool

    private func record(_ key: Key) {
        if capturesRootKeys { _ = sink.keys.insert(key.stringValue) }
    }

    mutating func encodeNil(forKey key: Key) throws { record(key) }
    mutating func encode(_: Bool, forKey key: Key) throws { record(key) }
    mutating func encode(_: String, forKey key: Key) throws { record(key) }
    mutating func encode(_: Double, forKey key: Key) throws { record(key) }
    mutating func encode(_: Float, forKey key: Key) throws { record(key) }
    mutating func encode(_: Int, forKey key: Key) throws { record(key) }
    mutating func encode(_: Int8, forKey key: Key) throws { record(key) }
    mutating func encode(_: Int16, forKey key: Key) throws { record(key) }
    mutating func encode(_: Int32, forKey key: Key) throws { record(key) }
    mutating func encode(_: Int64, forKey key: Key) throws { record(key) }
    mutating func encode(_: Int128, forKey key: Key) throws { record(key) }
    mutating func encode(_: UInt, forKey key: Key) throws { record(key) }
    mutating func encode(_: UInt8, forKey key: Key) throws { record(key) }
    mutating func encode(_: UInt16, forKey key: Key) throws { record(key) }
    mutating func encode(_: UInt32, forKey key: Key) throws { record(key) }
    mutating func encode(_: UInt64, forKey key: Key) throws { record(key) }
    mutating func encode(_: UInt128, forKey key: Key) throws { record(key) }
    mutating func encode<T: Encodable>(_: T, forKey key: Key) throws { record(key) }

    mutating func encodeIfPresent(_: Bool?, forKey key: Key) throws { record(key) }
    mutating func encodeIfPresent(_: String?, forKey key: Key) throws { record(key) }
    mutating func encodeIfPresent(_: Double?, forKey key: Key) throws { record(key) }
    mutating func encodeIfPresent(_: Float?, forKey key: Key) throws { record(key) }
    mutating func encodeIfPresent(_: Int?, forKey key: Key) throws { record(key) }
    mutating func encodeIfPresent(_: Int8?, forKey key: Key) throws { record(key) }
    mutating func encodeIfPresent(_: Int16?, forKey key: Key) throws { record(key) }
    mutating func encodeIfPresent(_: Int32?, forKey key: Key) throws { record(key) }
    mutating func encodeIfPresent(_: Int64?, forKey key: Key) throws { record(key) }
    mutating func encodeIfPresent(_: Int128?, forKey key: Key) throws { record(key) }
    mutating func encodeIfPresent(_: UInt?, forKey key: Key) throws { record(key) }
    mutating func encodeIfPresent(_: UInt8?, forKey key: Key) throws { record(key) }
    mutating func encodeIfPresent(_: UInt16?, forKey key: Key) throws { record(key) }
    mutating func encodeIfPresent(_: UInt32?, forKey key: Key) throws { record(key) }
    mutating func encodeIfPresent(_: UInt64?, forKey key: Key) throws { record(key) }
    mutating func encodeIfPresent(_: UInt128?, forKey key: Key) throws { record(key) }
    mutating func encodeIfPresent<T: Encodable>(_: T?, forKey key: Key) throws { record(key) }

    mutating func nestedContainer<NestedKey: CodingKey>(keyedBy _: NestedKey.Type, forKey key: Key) -> KeyedEncodingContainer<NestedKey> {
        record(key)
        return KeyedEncodingContainer(KnownKeyContainer<NestedKey>(sink: sink, codingPath: codingPath + [key], userInfo: userInfo, capturesRootKeys: false))
    }

    mutating func nestedUnkeyedContainer(forKey key: Key) -> any UnkeyedEncodingContainer {
        record(key)
        return KnownUnkeyedContainer(sink: sink, codingPath: codingPath + [key], userInfo: userInfo)
    }

    mutating func superEncoder() -> any Encoder {
        KnownKeyEncoder(sink: sink, codingPath: codingPath, userInfo: userInfo, capturesRootKeys: capturesRootKeys)
    }

    mutating func superEncoder(forKey key: Key) -> any Encoder {
        record(key)
        return KnownKeyEncoder(sink: sink, codingPath: codingPath + [key], userInfo: userInfo, capturesRootKeys: false)
    }
}

private struct KnownUnkeyedContainer: UnkeyedEncodingContainer {
    let sink: KeySink
    let codingPath: [any CodingKey]
    let userInfo: [CodingUserInfoKey: Any]
    var count: Int { 0 }

    mutating func encodeNil() throws {}
    mutating func encode<T: Encodable>(_: T) throws {}

    mutating func nestedContainer<NestedKey: CodingKey>(keyedBy _: NestedKey.Type) -> KeyedEncodingContainer<NestedKey> {
        KeyedEncodingContainer(KnownKeyContainer<NestedKey>(sink: sink, codingPath: codingPath, userInfo: userInfo, capturesRootKeys: false))
    }

    mutating func nestedUnkeyedContainer() -> any UnkeyedEncodingContainer { self }
    mutating func superEncoder() -> any Encoder { KnownKeyEncoder(sink: sink, codingPath: codingPath, userInfo: userInfo, capturesRootKeys: false) }
}

private struct KnownSingleContainer: SingleValueEncodingContainer {
    let codingPath: [any CodingKey]

    mutating func encodeNil() throws {}
    mutating func encode<T: Encodable>(_: T) throws {}
}
