internal import MemberwiseInit

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct OneOrMany<Element> {
    @Init(label: "_") public let elements: [Element]
}

extension OneOrMany: Decodable where Element: Decodable {
    public init(from decoder: any Decoder) throws(any Error) {
        let value = try decoder.singleValueContainer()
        elements = try value.decodeIfMatching([Element].self) ?? [value.decode(Element.self)]
    }
}

extension OneOrMany: Encodable where Element: Encodable {
    public func encode(to encoder: any Encoder) throws(any Error) {
        var value = encoder.singleValueContainer()
        switch (elements.first, elements.count) {
        case (let element?, 1): try value.encode(element)
        case (_, _): try value.encode(elements)
        }
    }
}

extension OneOrMany: Sendable where Element: Sendable {}

extension OneOrMany: Equatable where Element: Equatable {}

extension OneOrMany: Hashable where Element: Hashable {}
