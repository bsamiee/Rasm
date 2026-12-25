// --- [TYPES] ---------------------------------------------------------------------------

public struct JSONDocument<Known: Codable>: Codable {
    public var known: Known
    public let unknown: [String: JSONValue]

    public init(_ known: Known, keeping previous: Self? = nil) { (self.known, unknown) = (known, previous?.unknown ?? [:]) }

    public init(from decoder: any Decoder) throws(any Error) {
        var read: Set<String> = []
        known = try Known(
            from: PayloadDecoder(base: decoder, position: "_0") { key in
                read.insert(key)
                return true
            })
        let fields = try decoder.container(keyedBy: StringCodingKey.self)
        unknown = try Dictionary(uniqueKeysWithValues: fields.allKeys.filter { !read.contains($0.stringValue) }.map { ($0.stringValue, try fields.decode(JSONValue.self, forKey: $0)) })
    }

    public func encode(to encoder: any Encoder) throws(any Error) {
        var fields = encoder.container(keyedBy: StringCodingKey.self)
        try unknown.forEach { try fields.encode($0.value, forKey: StringCodingKey(stringValue: $0.key)) }
        try known.encode(to: encoder)
    }
}

extension JSONDocument: Sendable where Known: Sendable {}

extension JSONDocument: Equatable where Known: Equatable {}
