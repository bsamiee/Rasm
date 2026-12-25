// --- [OPERATIONS] ----------------------------------------------------------------------

extension Sequence<UInt8> {
    public func hexEncodedString(uppercase: Bool = false) -> String {
        let digits = Array((uppercase ? "0123456789ABCDEF" : "0123456789abcdef").utf8)
        let text = Array(self).reduce(into: [UInt8]()) { text, byte in
            text.append(digits[Int(byte >> 4)])
            text.append(digits[Int(byte & 0x0F)])
        }
        return String(decoding: text, as: UTF8.self)
    }
}

extension RangeReplaceableCollection<UInt8> { public init(hexEncoded text: some StringProtocol) throws(CodingError) { self.init(try bytes(of: String(text).utf8Span.span)) } }

private func bytes(of digits: Span<UInt8>) throws(CodingError) -> [UInt8] {
    switch digits.count % 2 {
    case 0: try stride(from: 0, to: digits.count, by: 2).map { offset throws(CodingError) in try nibble(digits, at: offset) << 4 | nibble(digits, at: offset + 1) }
    default: throw .oddLength(digits.count)
    }
}

private func nibble(_ digits: Span<UInt8>, at offset: Int) throws(CodingError) -> UInt8 {
    let byte = digits[offset]
    return switch (byte, byte | 0x20) {
    case (UInt8(ascii: "0")...UInt8(ascii: "9"), _): byte - UInt8(ascii: "0")
    case (_, UInt8(ascii: "a")...UInt8(ascii: "f")): (byte | 0x20) - UInt8(ascii: "a") + 10
    default: throw .unexpectedByte(byte, offset: offset)
    }
}
