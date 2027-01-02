public import Foundation

// --- [TYPES] ---------------------------------------------------------------------------

private struct DocumentField: Decodable {
    var queried = false

    init(from _: any Decoder) {}
}

@propertyWrapper public struct JSONDocument<Known> {
    public var known: Known
    public let unknown: [String: JSONValue]

    public init(_ known: Known, keeping previous: Self? = nil) { (self.known, unknown) = (known, previous?.unknown ?? [:]) }
    public init(wrappedValue: Known) { self.init(wrappedValue) }

    private init(from decoder: any Decoder, reading read: (PayloadDecoder) throws(any Error) -> Known) throws(any Error) {
        let (original, values) = try decoder.documentFields()
        var fields = consume original
        known = try read(PayloadDecoder(base: decoder, reserved: []) { fields[$0]?.queried = true })
        unknown = try fields.compactMapKeyedValues { name, field in field.queried ? nil : try values.decode(JSONValue.self, forKey: StringCodingKey(stringValue: name)) }
    }

    public var wrappedValue: Known {
        borrow { known }
        mutate { &known }
    }

    public var projectedValue: Self {
        borrow { self }
        mutate { &self }
    }

    private func encodeUnknown(to encoder: any Encoder, excluding written: Set<String>) throws(any Error) {
        var fields = encoder.container(keyedBy: StringCodingKey.self)
        try unknown.lazy.filter { !written.contains($0.key) }.forEach { try fields.encode($0.value, forKey: StringCodingKey(stringValue: $0.key)) }
    }
}

extension JSONDocument: Sendable where Known: Sendable {}
extension JSONDocument: Equatable where Known: Equatable {}
extension JSONDocument: Hashable where Known: Hashable {}
extension JSONDocument: Identifiable where Known: Identifiable { public var id: Known.ID { known.id } }

@propertyWrapper public struct KeepingUnknown<Value: Identifiable> {
    private var documents: [JSONDocument<Value>]

    public init(wrappedValue: [Value]) { documents = wrappedValue.map { JSONDocument($0) } }

    public var wrappedValue: [Value] {
        get { documents.map(\.known) }
        set { documents.replaceKnownValues(with: newValue) }
    }
}

extension KeepingUnknown: Sendable where Value: Sendable {}
extension KeepingUnknown: Equatable where Value: Equatable {}
extension KeepingUnknown: Hashable where Value: Hashable {}

// --- [CODING] --------------------------------------------------------------------------

extension KeepingUnknown: Decodable where Value: Decodable {
    public init(from decoder: any Decoder) throws(any Error) { documents = try decoder.singleValueContainer().decode([JSONDocument<Value>].self) }
}

extension KeepingUnknown: Encodable where Value: Encodable { public func encode(to encoder: any Encoder) throws(any Error) { try documents.encode(to: encoder) } }

extension JSONDocument: Decodable where Known: Decodable { public init(from decoder: any Decoder) throws(any Error) { try self.init(from: decoder) { try $0.decode(Known.self) } } }

extension JSONDocument: Encodable where Known: Encodable { public func encode(to encoder: any Encoder) throws(any Error) { try encodeUnknown(to: encoder, excluding: encoder.encodePayload(known)) } }

extension JSONDocument: DecodableWithConfiguration where Known: DecodableWithConfiguration {
    public init(from decoder: any Decoder, configuration: Known.DecodingConfiguration) throws(any Error) { try self.init(from: decoder) { try Known(from: $0, configuration: configuration) } }
}

extension JSONDocument: EncodableWithConfiguration where Known: EncodableWithConfiguration {
    public func encode(to encoder: any Encoder, configuration: Known.EncodingConfiguration) throws(any Error) {
        try encodeUnknown(to: encoder, excluding: encoder.encodePayload { try known.encode(to: $0, configuration: configuration) })
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension BidirectionalCollection {
    public func replacingKnownValues<Value: Identifiable>(with values: some Sequence<Value>) -> [Element] where Element == JSONDocument<Value> {
        var previous = Dictionary(grouping: reversed(), by: \.id)
        return values.map { Element($0, keeping: previous[$0.id]?.popLast()) }
    }
}

extension RangeReplaceableCollection where Self: BidirectionalCollection {
    public mutating func replaceKnownValues<Value: Identifiable>(with values: some Sequence<Value>) where Element == JSONDocument<Value> {
        replaceSubrange(startIndex..<endIndex, with: replacingKnownValues(with: values))
    }
}

extension Decoder {
    fileprivate func documentFields(excluding reserved: Set<String> = []) throws(any Error) -> ([String: DocumentField], KeyedDecodingContainer<StringCodingKey>) {
        switch self {
        case let payload as PayloadDecoder:
            let (names, fields) = try payload.base.documentFields(excluding: reserved.union(payload.reserved))
            return (names, payload.observing(fields))
        default:
            let values = try container(keyedBy: StringCodingKey.self)
            var names = try singleValueContainer().decode([String: DocumentField].self)
            reserved.forEach { names[$0] = nil }
            let renamed = names.keys.lazy.filter { !values.contains(StringCodingKey(stringValue: $0)) }.min()
            try renamed.map { name in
                DecodingError.dataCorruptedError(
                    forKey: StringCodingKey(stringValue: name), in: values, debugDescription: "The decoder's key strategy renames '\(name)'. A document requires the original field names.")
            }?.raise()
            return (names, values)
        }
    }
}
