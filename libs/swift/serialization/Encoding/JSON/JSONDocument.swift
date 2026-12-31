// --- [TYPES] ---------------------------------------------------------------------------

public struct JSONDocument<Known: Codable>: Codable {
    public var known: Known
    public let unknown: [String: JSONValue]

    public init(_ known: Known, keeping previous: Self? = nil) { (self.known, unknown) = (known, previous?.unknown ?? [:]) }

    public init(from decoder: any Decoder) throws(any Error) {
        var queried: Set<String> = []
        known = try decoder.decodePayload(Known.self, besides: []) { key in queried.insert(key) }
        let fields = try decoder.container(keyedBy: StringCodingKey.self)
        let keys = fields.allKeys
        unknown =
            switch try decoder.objectKeys().subtracting(keys.lazy.map(\.stringValue)).min() {
            case nil: try Dictionary(uniqueKeysWithValues: keys.lazy.filter { !queried.contains($0.stringValue) }.map { ($0.stringValue, try fields.decode(JSONValue.self, forKey: $0)) })
            case let renamed?:
                throw DecodingError.dataCorrupted(
                    .init(codingPath: decoder.codingPath, debugDescription: "A document keeps each field under its written name, and the decoder's key strategy renames '\(renamed)'"))
            }
    }

    public func encode(to encoder: any Encoder) throws(any Error) {
        let written = try encoder.encodePayload(known)
        var fields = encoder.container(keyedBy: StringCodingKey.self)
        try unknown.lazy.filter { !written.contains($0.key) }.forEach { try fields.encode($0.value, forKey: StringCodingKey(stringValue: $0.key)) }
    }
}

extension JSONDocument: Sendable where Known: Sendable {}

extension JSONDocument: Equatable where Known: Equatable {}
