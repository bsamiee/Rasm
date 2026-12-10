// --- [MODELS] --------------------------------------------------------------------------

public struct JSONDocument<Known: Codable & Sendable>: Codable, Sendable {
    public let fields: [String: JSONValue]
    public var known: Known
    private let sourceKeyMap: [String: String]

    public init(fields: [String: JSONValue], known: Known) {
        self.fields = fields
        self.known = known
        sourceKeyMap = [:]
    }

    private init(fields: [String: JSONValue], known: Known, sourceKeyMap: [String: String]) {
        self.fields = fields
        self.known = known
        self.sourceKeyMap = sourceKeyMap
    }

    public init(from decoder: any Decoder) throws {
        let decodedFields = try decoder.singleValueContainer().decode([String: JSONValue].self)
        let sink = SourceKeySink(sourceKeys: Set(decodedFields.keys))
        fields = decodedFields
        known = try Known(from: TrackedDecoder(base: decoder, sink: sink))
        sourceKeyMap = sink.map
    }

    public func replacingKnown(_ known: Known) -> Self {
        Self(fields: fields, known: known, sourceKeyMap: sourceKeyMap)
    }

    public func encode(to encoder: any Encoder) throws {
        let sink = KeySink()
        try known.encode(to: KnownKeyEncoder(sink: sink, codingPath: encoder.codingPath, userInfo: encoder.userInfo, capturesRootKeys: true))
        let owned = sink.keys.union(sink.keys.compactMap { key in sourceKeyMap[key] })
        try fields.filter { key, _ in !owned.contains(key) }.encode(to: encoder)
        try known.encode(to: encoder)
    }
}

private struct LookupKey: CodingKey {
    let stringValue: String
    var intValue: Int? { nil }

    init(_ stringValue: String) { self.stringValue = stringValue }
    init?(stringValue: String) { self.stringValue = stringValue }
    init?(intValue _: Int) { nil }
}

private final class SourceKeySink {
    let sourceKeys: Set<String>
    var map: [String: String] = [:]

    init(sourceKeys: Set<String>) {
        self.sourceKeys = sourceKeys
    }

    func record<Key: CodingKey>(_ key: Key, in base: KeyedDecodingContainer<Key>, lookup: KeyedDecodingContainer<LookupKey>) {
        let keyName = key.stringValue
        guard map[keyName] == nil, !sourceKeys.contains(keyName), base.contains(key) else { return }
        map[keyName] = sourceKeys.first { candidate in !lookup.contains(LookupKey(candidate)) && fromSnakeCase(candidate) == keyName }
    }
}

private func fromSnakeCase(_ key: String) -> String {
    guard !key.isEmpty, let first = key.firstIndex(where: { ch in ch != "_" }), let last = key.lastIndex(where: { ch in ch != "_" }) else {
        return key
    }
    let leading = key[..<first]
    let trailing = key[key.index(after: last)...]
    let words = key[first...last].split(separator: "_", omittingEmptySubsequences: true)
    let camel = words.first.map { head in String(head) + words.dropFirst().map { word in word.prefix(1).uppercased() + word.dropFirst() }.joined() } ?? ""
    return String(leading) + camel + String(trailing)
}

private struct TrackedDecoder: Decoder {
    let base: any Decoder
    let sink: SourceKeySink

    var codingPath: [any CodingKey] { base.codingPath }
    var userInfo: [CodingUserInfoKey: Any] { base.userInfo }

    func container<Key: CodingKey>(keyedBy type: Key.Type) throws -> KeyedDecodingContainer<Key> {
        KeyedDecodingContainer(
            TrackedKeyedDecodingContainer(
                base: try base.container(keyedBy: type),
                lookup: try base.container(keyedBy: LookupKey.self),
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

private struct TrackedKeyedDecodingContainer<Key: CodingKey>: KeyedDecodingProxy {
    let base: KeyedDecodingContainer<Key>
    let lookup: KeyedDecodingContainer<LookupKey>
    let sink: SourceKeySink

    func prepareKey(_ key: Key) -> Key {
        sink.record(key, in: base, lookup: lookup)
        return key
    }

    func prepareOptionalKey(_ key: Key) -> Key? { prepareKey(key) }
    func contains(_ key: Key) -> Bool { base.contains(prepareKey(key)) }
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

private struct KnownKeyContainer<Key: CodingKey>: UniformKeyedEncodingContainer {
    let sink: KeySink
    let codingPath: [any CodingKey]
    let userInfo: [CodingUserInfoKey: Any]
    let capturesRootKeys: Bool

    private func record(_ key: Key) {
        guard capturesRootKeys else { return }
        _ = sink.keys.insert(key.stringValue)
    }

    mutating func encodeNil(forKey key: Key) throws { record(key) }
    mutating func encodeValue<T: Encodable>(_: T, forKey key: Key) throws { record(key) }
    mutating func encodeOptional<T: Encodable>(_: T?, forKey key: Key) throws { record(key) }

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

private struct KnownUnkeyedContainer: UnkeyedEncodingContainer, UniformScalarEncodingContainer {
    let sink: KeySink
    let codingPath: [any CodingKey]
    let userInfo: [CodingUserInfoKey: Any]
    var count: Int { 0 }

    mutating func writeNil() throws {}
    mutating func writeValue<T: Encodable>(_: T) throws {}

    mutating func nestedContainer<NestedKey: CodingKey>(keyedBy _: NestedKey.Type) -> KeyedEncodingContainer<NestedKey> {
        KeyedEncodingContainer(KnownKeyContainer<NestedKey>(sink: sink, codingPath: codingPath, userInfo: userInfo, capturesRootKeys: false))
    }

    mutating func nestedUnkeyedContainer() -> any UnkeyedEncodingContainer { self }
    mutating func superEncoder() -> any Encoder { KnownKeyEncoder(sink: sink, codingPath: codingPath, userInfo: userInfo, capturesRootKeys: false) }
}

private struct KnownSingleContainer: SingleValueEncodingContainer, UniformScalarEncodingContainer {
    let codingPath: [any CodingKey]

    mutating func writeNil() throws {}
    mutating func writeValue<T: Encodable>(_: T) throws {}
}
