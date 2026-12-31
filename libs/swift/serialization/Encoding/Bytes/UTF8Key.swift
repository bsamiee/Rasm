internal import MemberwiseInit

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.package) package struct UTF8Key: Hashable, Sendable {
    @Init(.package, label: "_") private let text: String

    package static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.text.isTriviallyIdentical(to: rhs.text) || lhs.text.utf8Span.bytesEqual(to: rhs.text.utf8)
    }

    package func hash(into hasher: inout Hasher) {
        let bytes = text.utf8Span.span.bytes
        hasher.combine(bytes.byteCount)
        hasher.combine(bytes: bytes)
    }
}
