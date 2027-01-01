// --- [TYPES] ---------------------------------------------------------------------------

package struct UTF8Key: Hashable, Sendable {
    package let text: String

    package init(_ text: consuming String) {
        text.makeContiguousUTF8()
        self.text = text
    }

    package static func == (lhs: Self, rhs: Self) -> Bool { lhs.text.isTriviallyIdentical(to: rhs.text) || lhs.text.utf8Span.bytesEqual(to: rhs.text.utf8) }

    package func hash(into hasher: inout Hasher) {
        let bytes = text.utf8Span.span.bytes
        hasher.combine(bytes.byteCount)
        hasher.combine(bytes: bytes)
    }
}
