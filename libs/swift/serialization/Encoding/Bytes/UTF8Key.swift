// --- [TYPES] ---------------------------------------------------------------------------

public struct UTF8Key: Hashable, Sendable {
    public let text: String

    public init(_ text: consuming String) {
        text.makeContiguousUTF8()
        self.text = text
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.text.isTriviallyIdentical(to: rhs.text) || lhs.text.utf8.count == rhs.text.utf8.count && lhs.text.utf8Span.bytesEqual(to: rhs.text.utf8)
    }

    public func hash(into hasher: inout Hasher) {
        let bytes = text.utf8Span.span.bytes
        hasher.combine(bytes.byteCount)
        hasher.combine(bytes: bytes)
    }
}
