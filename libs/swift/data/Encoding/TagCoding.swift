// --- [TYPES] ---------------------------------------------------------------------------

private enum TagCodingKey: String, CodingKey {
    case tag = "_tag"
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Encoder {
    package func encodeTag(_ tag: String) throws {
        var fields = container(keyedBy: TagCodingKey.self)
        try fields.encode(tag, forKey: .tag)
    }

    package func encodeTag<Keys: CodingKey>(_ tag: String, keyedBy _: Keys.Type) throws -> KeyedEncodingContainer<Keys> {
        try encodeTag(tag)
        return container(keyedBy: Keys.self)
    }

    package func encodeTagged(_ tag: String, _ value: some Encodable) throws {
        try encodeTag(tag)
        try value.encode(to: self)
    }

    package func encodeTagged<Key: CodingKey>(_ tag: String, key: Key, value: some Encodable) throws {
        var fields = try encodeTag(tag, keyedBy: Key.self)
        try fields.encode(value, forKey: key)
    }

    package func encodeTagged<Keys: CodingKey>(_ tag: String, keyedBy _: Keys.Type, _ fill: (inout KeyedEncodingContainer<Keys>) throws -> Void) throws {
        var fields = try encodeTag(tag, keyedBy: Keys.self)
        try fill(&fields)
    }
}

extension Decoder {
    package func decodeTag<Tag: RawRepresentable<String>>(_: Tag.Type = Tag.self) throws -> Tag {
        let fields = try container(keyedBy: TagCodingKey.self)
        let raw: String = try fields.decode(String.self, forKey: .tag)
        guard let tag = Tag(rawValue: raw) else {
            throw DecodingError.dataCorruptedError(forKey: .tag, in: fields, debugDescription: "\(raw) is not a valid \(Tag.self)")
        }
        return tag
    }

    package func decodeTag<Tag: RawRepresentable<String>, Keys: CodingKey>(
        _: Tag.Type,
        keyedBy _: Keys.Type,
    ) throws -> (tag: Tag, fields: KeyedDecodingContainer<Keys>) {
        (try decodeTag(Tag.self), try container(keyedBy: Keys.self))
    }
}
