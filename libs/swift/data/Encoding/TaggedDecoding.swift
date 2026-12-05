// --- [TYPES] ---------------------------------------------------------------------------

package protocol TaggedDecoding: Decodable {
    associatedtype Tag: RawRepresentable<String>

    init(tag: Tag, from decoder: any Decoder) throws
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension TaggedDecoding {
    package init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingField.self)
        let raw = try fields.decode(String.self, forKey: .tag)
        guard let tag = Tag(rawValue: raw) else {
            throw DecodingError.dataCorruptedError(forKey: .tag, in: fields, debugDescription: "\(raw) is not a valid \(Self.self)")
        }
        try self.init(tag: tag, from: decoder)
    }
}
