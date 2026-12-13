public import Foundation

// --- [MODELS] --------------------------------------------------------------------------

/// Reads a keyed model while retaining every original JSON field. On encode, the model's writes replace its owned fields.
/// Use `Keys` for aliases and wire spelling at the document boundary. The decoder's key strategy must leave that boundary unchanged.
public struct JSONDocument<Known: Codable & Sendable>: Codable, DecodableWithConfiguration, EncodableWithConfiguration, Sendable {
    // --- [KEYS]

    public struct Keys: Sendable {
        public struct Field: Sendable {
            public let name: String
            public let aliases: [String]

            public init(_ name: String, aliases: [String] = []) {
                self.name = name
                self.aliases = aliases
            }

            fileprivate var spellings: [String] { [name] + aliases }
        }

        private let fields: [String: Field]
        private let modelKeys: [String: String]

        public init<Key: CodingKey & Hashable>(_ fields: [Key: Field]) throws(CodingError) {
            let byModelKey = Dictionary(grouping: fields, by: { $0.key.stringValue })
            let byWireKey = Dictionary(grouping: fields.flatMap { key, field in field.spellings.map { ($0, key.stringValue) } }, by: \.0).mapValues { Set($0.map(\.1)) }
            let conflict = byModelKey.keys.sorted().first { byModelKey[$0]?.count != 1 } ?? byWireKey.keys.sorted().first { byWireKey[$0]?.count != 1 }
            (self.fields, modelKeys) =
                switch conflict {
                case let key?: throw CodingError(.keyConflict(StringCodingKey(stringValue: key)))
                case nil: (byModelKey.compactMapValues { $0.first?.value }, byWireKey.compactMapValues(\.first))
                }
        }

        public init() {
            fields = [:]
            modelKeys = [:]
        }

        fileprivate subscript(_ modelKey: String) -> Field { fields[modelKey] ?? Field(modelKey) }

        fileprivate func modelKey(for name: String) -> String { modelKeys[name] ?? name }

        fileprivate func permits(_ spelling: String, for modelKey: String) -> Bool { modelKeys[spelling].map { $0 == modelKey } ?? true }
    }

    // --- [FIELDS]

    public let fields: [String: JSONValue]
    public var known: Known
    private let keys: Keys

    public init(fields: [String: JSONValue], known: Known, keys: Keys = Keys()) {
        self.fields = fields
        self.known = known
        self.keys = keys
    }

    public consuming func replacingKnown(_ known: Known) -> Self {
        self.known = known
        return self
    }

    // --- [CODING]

    public init(from decoder: any Decoder) throws(DecodingError) { try self.init(from: decoder, configuration: Keys()) }

    public init(from decoder: any Decoder, configuration: Keys) throws(DecodingError) {
        (fields, known) = try DecodingError.converting(at: decoder.codingPath) {
            let raw = try decoder.singleValueContainer().decode([String: JSONValue].self)
            let container = try decoder.container(keyedBy: StringCodingKey.self)
            let model = DocumentDecoder<Known>(base: decoder, fields: container, keys: configuration)
            return switch Set(container.allKeys.map(\.stringValue)) {
            case Set(raw.keys): try (raw, model.validated(Known(from: model)))
            default: throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "JSONDocument requires wire keys at the document boundary"))
            }
        }
        keys = configuration
    }

    public func encode(to encoder: any Encoder) throws(EncodingError) { try encode(to: encoder, configuration: keys) }

    public func encode(to encoder: any Encoder, configuration: Keys) throws(EncodingError) {
        let capture = DocumentEncoder<Known>(source: keys, destination: configuration, context: EncodingContext(codingPath: encoder.codingPath, userInfo: encoder.userInfo))
        try EncodingError.converting(known, at: encoder.codingPath) { try known.encode(to: capture) }
        try capture.validate(known)
        let untouched = Dictionary(uniqueKeysWithValues: fields.lazy.compactMap { key, value in capture.owners[key] == nil ? (key, WireField.value(value)) : nil })
        try EncodingError.converting(fields, at: encoder.codingPath) {
            var container = encoder.singleValueContainer()
            try container.encode(untouched.merging(capture.values, uniquingKeysWith: { _, known in known }))
        }
    }
}

private enum DocumentShape {
    case unwritten
    case keyed
    case incompatible

    mutating func openKeyedContainer() {
        self =
            switch self {
            case .unwritten: .keyed
            case .keyed, .incompatible: self
            }
    }
}

private final class DocumentDecoder<Known: Codable & Sendable>: Decoder {
    let base: any Decoder
    let fields: KeyedDecodingContainer<StringCodingKey>
    let keys: JSONDocument<Known>.Keys
    private var shape = DocumentShape.unwritten

    var codingPath: [any CodingKey] { base.codingPath }
    var userInfo: [CodingUserInfoKey: Any] { base.userInfo }

    init(base: any Decoder, fields: KeyedDecodingContainer<StringCodingKey>, keys: JSONDocument<Known>.Keys) {
        self.base = base
        self.fields = fields
        self.keys = keys
    }

    func container<Key: CodingKey>(keyedBy _: Key.Type) -> KeyedDecodingContainer<Key> {
        shape.openKeyedContainer()
        return KeyedDecodingContainer(DocumentDecodingFields<Key, Known>(base: fields, keys: keys))
    }

    func unkeyedContainer() throws(DecodingError) -> any UnkeyedDecodingContainer { throw shapeMismatch() }

    func singleValueContainer() throws(DecodingError) -> any SingleValueDecodingContainer { throw shapeMismatch() }

    func validated(_ model: Known) throws(DecodingError) -> Known {
        switch shape {
        case .keyed: model
        case .unwritten, .incompatible: throw shapeMismatch()
        }
    }

    private func shapeMismatch() -> DecodingError { .typeMismatch(Known.self, .init(codingPath: codingPath, debugDescription: "A JSON document model must decode a keyed object")) }
}

private struct DocumentDecodingFields<Key: CodingKey, Known: Codable & Sendable>: KeyedDecodingAdapter {
    let base: KeyedDecodingContainer<StringCodingKey>
    let keys: JSONDocument<Known>.Keys

    var allKeys: [Key] { Set(base.allKeys.map { keys.modelKey(for: $0.stringValue) }).compactMap { Key(stringValue: $0) } }

    func prepareKey(_ key: Key) throws(DecodingError) -> StringCodingKey { try wireKey(for: key) }

    func prepareOptionalKey(_ key: Key) -> StringCodingKey? { resolvedWireKey(for: key) }

    func contains(_ key: Key) -> Bool { resolvedWireKey(for: key).map(base.contains) ?? false }

    func superDecoder() throws(DecodingError) -> any Decoder { try DecodingError.converting(at: codingPath) { try base.superDecoder(forKey: wireKey(for: StringCodingKey(stringValue: "super"))) } }

    private func resolvedWireKey(for key: any CodingKey) -> StringCodingKey? {
        let names = keys[key.stringValue]
        let primary = StringCodingKey(stringValue: names.name)
        return switch keys.modelKey(for: names.name) {
        case key.stringValue: names.aliases.isEmpty || base.contains(primary) ? primary : names.aliases.lazy.map(StringCodingKey.init(stringValue:)).first(where: base.contains) ?? primary
        default: nil
        }
    }

    private func wireKey(for key: any CodingKey) throws(DecodingError) -> StringCodingKey {
        switch resolvedWireKey(for: key) {
        case let resolved?: resolved
        case nil: throw .keyNotFound(key, .init(codingPath: codingPath, debugDescription: "JSON key is owned by another model field"))
        }
    }
}

private enum WireField: Encodable {
    case value(any Encodable)
    case object(RecordedValue)
    case array(RecordedArray)

    var contents: any Encodable {
        switch self {
        case .value(let value): value
        case .object(let value): value
        case .array(let value): value
        }
    }

    func encode(to encoder: any Encoder) throws(EncodingError) {
        try EncodingError.converting(contents, at: encoder.codingPath) {
            var container = encoder.singleValueContainer()
            try container.encode(contents)
        }
    }
}

private struct EncodingContext {
    let codingPath: [any CodingKey]
    let userInfo: [CodingUserInfoKey: Any]

    func appending(_ key: any CodingKey) -> Self { Self(codingPath: codingPath + [key], userInfo: userInfo) }
}

private final class DocumentEncoder<Known: Codable & Sendable>: Encoder {
    // --- [STATE]

    let source: JSONDocument<Known>.Keys
    let destination: JSONDocument<Known>.Keys
    let context: EncodingContext
    private var shape = DocumentShape.unwritten
    private var conflict: String?
    private(set) var owners: [String: String] = [:]
    private(set) var values: [String: WireField] = [:]

    var codingPath: [any CodingKey] { context.codingPath }
    var userInfo: [CodingUserInfoKey: Any] { context.userInfo }

    init(source: JSONDocument<Known>.Keys, destination: JSONDocument<Known>.Keys, context: EncodingContext) {
        self.source = source
        self.destination = destination
        self.context = context
    }

    // --- [CAPTURE]

    func container<Key: CodingKey>(keyedBy _: Key.Type) -> KeyedEncodingContainer<Key> {
        shape.openKeyedContainer()
        return KeyedEncodingContainer(
            RecordedFields<Key>(
                context: context, childKey: { StringCodingKey(stringValue: self.destination[$0.stringValue].name) },
                read: { key in
                    let name = self.destination[key.stringValue].name
                    return self.owners[name] == key.stringValue ? self.values[name] : nil
                }, write: record))
    }

    func unkeyedContainer() -> any UnkeyedEncodingContainer {
        shape = .incompatible
        return RecordedArray(context: context)
    }

    func singleValueContainer() -> any SingleValueEncodingContainer {
        shape = .incompatible
        return RecordedValue(context: context)
    }

    func validate(_ known: Known) throws(EncodingError) {
        let outcome: Result<Void, EncodingError> =
            switch (shape, conflict) {
            case (.keyed, nil): .success(())
            case (.keyed, let conflict?): .failure(.invalidValue(known, .init(codingPath: codingPath, debugDescription: "Several model fields claim JSON key '\(conflict)'")))
            case (.unwritten, _), (.incompatible, _): .failure(.invalidValue(known, .init(codingPath: codingPath, debugDescription: "A JSON document model must encode a keyed object")))
            }
        try outcome.get()
    }

    private func record(_ key: any CodingKey, _ value: WireField?) {
        let modelKey = key.stringValue
        let field = destination[modelKey]
        (field.spellings + source[modelKey].spellings).forEach { spelling in
            let owner = owners[spelling, default: modelKey]
            conflict = owner == modelKey && source.permits(spelling, for: modelKey) && destination.permits(spelling, for: modelKey) ? conflict : spelling
            owners[spelling] = owner
        }
        values[field.name] = value ?? values[field.name]
    }
}

private struct RecordedFields<Key: CodingKey>: KeyedEncodingContainerProtocol {
    let context: EncodingContext
    let childKey: (any CodingKey) -> any CodingKey
    let read: (any CodingKey) -> WireField?
    let write: (any CodingKey, WireField?) -> Void

    var codingPath: [any CodingKey] { context.codingPath }

    func encodeNil(forKey key: Key) { write(key, .value(Optional<Never>.none)) }
    func encode<Value: Encodable>(_ value: Value, forKey key: Key) { write(key, .value(value)) }
    func encode(_ value: Int128, forKey key: Key) { write(key, .value(value)) }
    func encode(_ value: UInt128, forKey key: Key) { write(key, .value(value)) }
    func encodeIfPresent<Value: Encodable>(_ value: Value?, forKey key: Key) { writeOptional(value, forKey: key) }
    func encodeIfPresent(_ value: Bool?, forKey key: Key) { writeOptional(value, forKey: key) }
    func encodeIfPresent(_ value: String?, forKey key: Key) { writeOptional(value, forKey: key) }
    func encodeIfPresent(_ value: Double?, forKey key: Key) { writeOptional(value, forKey: key) }
    func encodeIfPresent(_ value: Float?, forKey key: Key) { writeOptional(value, forKey: key) }
    func encodeIfPresent(_ value: Int?, forKey key: Key) { writeOptional(value, forKey: key) }
    func encodeIfPresent(_ value: Int8?, forKey key: Key) { writeOptional(value, forKey: key) }
    func encodeIfPresent(_ value: Int16?, forKey key: Key) { writeOptional(value, forKey: key) }
    func encodeIfPresent(_ value: Int32?, forKey key: Key) { writeOptional(value, forKey: key) }
    func encodeIfPresent(_ value: Int64?, forKey key: Key) { writeOptional(value, forKey: key) }
    func encodeIfPresent(_ value: Int128?, forKey key: Key) { writeOptional(value, forKey: key) }
    func encodeIfPresent(_ value: UInt?, forKey key: Key) { writeOptional(value, forKey: key) }
    func encodeIfPresent(_ value: UInt8?, forKey key: Key) { writeOptional(value, forKey: key) }
    func encodeIfPresent(_ value: UInt16?, forKey key: Key) { writeOptional(value, forKey: key) }
    func encodeIfPresent(_ value: UInt32?, forKey key: Key) { writeOptional(value, forKey: key) }
    func encodeIfPresent(_ value: UInt64?, forKey key: Key) { writeOptional(value, forKey: key) }
    func encodeIfPresent(_ value: UInt128?, forKey key: Key) { writeOptional(value, forKey: key) }

    private func writeOptional<Value: Encodable>(_ value: Value?, forKey key: Key) { write(key, value.map { .value($0) }) }

    func nestedContainer<NestedKey: CodingKey>(keyedBy type: NestedKey.Type, forKey key: Key) -> KeyedEncodingContainer<NestedKey> {
        switch read(key) {
        case .some(.object(let nested)): return nested.container(keyedBy: type)
        default:
            let nested = RecordedValue(context: context.appending(childKey(key)))
            write(key, .object(nested))
            return nested.container(keyedBy: type)
        }
    }

    func nestedUnkeyedContainer(forKey key: Key) -> any UnkeyedEncodingContainer {
        switch read(key) {
        case .some(.array(let nested)): return nested
        default:
            let nested = RecordedArray(context: context.appending(childKey(key)))
            write(key, .array(nested))
            return nested
        }
    }

    func superEncoder() -> any Encoder { child(for: StringCodingKey(stringValue: "super")) }

    func superEncoder(forKey key: Key) -> any Encoder { child(for: key) }

    private func child(for key: any CodingKey) -> RecordedValue {
        let child = RecordedValue(context: context.appending(childKey(key)))
        write(key, .value(child))
        return child
    }
}

private final class RecordedValue: Encoder, Encodable, SingleValueEncodingContainer {
    let context: EncodingContext
    private var writes: [(any Encoder) throws(EncodingError) -> Void] = []
    private var fields: [String: WireField] = [:]

    var codingPath: [any CodingKey] { context.codingPath }
    var userInfo: [CodingUserInfoKey: Any] { context.userInfo }

    init(context: EncodingContext) { self.context = context }

    func container<Key: CodingKey>(keyedBy type: Key.Type) -> KeyedEncodingContainer<Key> {
        writes.append { encoder in _ = encoder.container(keyedBy: type) }
        return KeyedEncodingContainer(
            RecordedFields<Key>(context: context, childKey: { $0 }, read: { self.fields[$0.stringValue] }) { key, value in
                switch value {
                case let field?:
                    self.fields[key.stringValue] = field
                    self.writes.append { encoder throws(EncodingError) in
                        func write<Field: CodingKey>(at key: Field) throws(EncodingError) {
                            try EncodingError.converting(field.contents, at: encoder.codingPath + [key]) {
                                var container = encoder.container(keyedBy: Field.self)
                                try container.encode(field.contents, forKey: key)
                            }
                        }
                        try write(at: key)
                    }
                case nil: ()
                }
            })
    }

    func unkeyedContainer() -> any UnkeyedEncodingContainer {
        let array = RecordedArray(context: context)
        writes.append { encoder throws(EncodingError) in try array.encode(to: encoder) }
        return array
    }

    func singleValueContainer() -> any SingleValueEncodingContainer { self }

    func encodeNil() { writes.append { encoder throws(EncodingError) in try WireField.value(Optional<Never>.none).encode(to: encoder) } }
    func encode<Value: Encodable>(_ value: Value) { writes.append { encoder throws(EncodingError) in try WireField.value(value).encode(to: encoder) } }
    func encode(_ value: Int128) { writes.append { encoder throws(EncodingError) in try WireField.value(value).encode(to: encoder) } }
    func encode(_ value: UInt128) { writes.append { encoder throws(EncodingError) in try WireField.value(value).encode(to: encoder) } }

    func encode(to encoder: any Encoder) throws(EncodingError) {
        switch writes.count {
        case 0: _ = encoder.container(keyedBy: StringCodingKey.self)
        default: try writes.reduce(Result<Void, EncodingError>.success(())) { result, write in result.flatMap { Result { () throws(EncodingError) in try write(encoder) } } }.get()
        }
    }
}

private final class RecordedArray: UnkeyedEncodingContainer, Encodable {
    let context: EncodingContext
    private var values: [any Encodable] = []

    var codingPath: [any CodingKey] { context.codingPath }
    var count: Int { values.count }

    init(context: EncodingContext) { self.context = context }

    func encodeNil() { values.append(Optional<Never>.none) }
    func encode<Value: Encodable>(_ value: Value) { values.append(value) }
    func encode(_ value: Int128) { values.append(value) }
    func encode(_ value: UInt128) { values.append(value) }

    func nestedContainer<Key: CodingKey>(keyedBy type: Key.Type) -> KeyedEncodingContainer<Key> { child().container(keyedBy: type) }

    func nestedUnkeyedContainer() -> any UnkeyedEncodingContainer {
        let array = RecordedArray(context: context.appending(count.codingKey))
        values.append(array)
        return array
    }

    func superEncoder() -> any Encoder { child() }

    private func child() -> RecordedValue {
        let nested = RecordedValue(context: context.appending(count.codingKey))
        values.append(nested)
        return nested
    }

    func encode(to encoder: any Encoder) throws(EncodingError) {
        try EncodingError.converting(values, at: encoder.codingPath) {
            var container = encoder.unkeyedContainer()
            try values.forEach { value in try container.encode(value) }
        }
    }
}
