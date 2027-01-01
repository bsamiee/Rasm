internal import Algorithms

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Sequence<UInt8> {
    public func hexEncodedString(uppercase: Bool = false) -> String {
        let alphabet = uppercase ? "0123456789ABCDEF" : "0123456789abcdef"
        let digits = alphabet.utf8Span.span
        var output: [UInt8] = []
        output.reserveCapacity(underestimatedCount * 2)
        forEach { byte in
            output.append(digits[Int(byte >> 4)])
            output.append(digits[Int(byte & 0x0F)])
        }
        return String(decoding: output, as: UTF8.self)
    }
}

extension RangeReplaceableCollection<UInt8> {
    public init(hexEncoded text: some StringProtocol) throws(CodingError) {
        let digits = text.utf8.enumerated()
        let count = digits.count
        try CodingError.require(count.isMultiple(of: 2), .oddLength(count))
        self.init()
        reserveCapacity(count / 2)
        try digits.adjacentPairs().striding(by: 2).forEach { high, low throws(CodingError) in append(try nibble(high.element, at: high.offset) << 4 | nibble(low.element, at: low.offset)) }
    }
}

private func nibble(_ byte: UInt8, at offset: Int) throws(CodingError) -> UInt8 {
    switch (byte, byte | 0x20) {
    case (UInt8(ascii: "0")...UInt8(ascii: "9"), _): byte - UInt8(ascii: "0")
    case (_, UInt8(ascii: "a")...UInt8(ascii: "f")): (byte | 0x20) - UInt8(ascii: "a") + 10
    default: throw .unexpectedByte(byte, offset: offset)
    }
}
