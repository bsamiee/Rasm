internal import Algorithms

// --- [VALUES] --------------------------------------------------------------------------

private let lowercaseDigits = hexadecimalDigits(firstLetter: UInt8(ascii: "a"))
private let uppercaseDigits = hexadecimalDigits(firstLetter: UInt8(ascii: "A"))

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Sequence<UInt8> { public func hexEncodedString(uppercase: Bool = false) -> String { hexadecimal(uppercase: uppercase) { $0 } } }

extension Span<UInt8> { public func hexEncodedString(uppercase: Bool = false) -> String { bytes.hexEncodedString(uppercase: uppercase) } }

extension RawSpan { public func hexEncodedString(uppercase: Bool = false) -> String { byteOffsets.hexadecimal(uppercase: uppercase) { self[$0] } } }

private func hexadecimalDigits(firstLetter: UInt8) -> [16 of Unicode.Scalar] {
    let decimal = UInt8(ascii: "0")...UInt8(ascii: "9")
    return .init { index in Unicode.Scalar(index < decimal.count ? decimal.lowerBound + UInt8(index) : firstLetter + UInt8(index - decimal.count)) }
}

extension Sequence {
    fileprivate func hexadecimal(uppercase: Bool, byte: (Element) -> UInt8) -> String {
        let digits = uppercase ? uppercaseDigits.span : lowercaseDigits.span
        var output = String.UnicodeScalarView()
        output.reserveCapacity(underestimatedCount * 2)
        forEach { element in
            let (high, low) = Int(byte(element)).quotientAndRemainder(dividingBy: digits.count)
            output.append(digits[high])
            output.append(digits[low])
        }
        return String(output)
    }
}

extension RangeReplaceableCollection<UInt8> {
    public init(hexEncoded text: some StringProtocol) throws(CodingError) {
        let digits = text.utf8.enumerated()
        let count = digits.count
        try CodingError.require(count.isMultiple(of: 2), .oddLength(count))
        self.init()
        reserveCapacity(count / 2)
        try digits.adjacentPairs().striding(by: 2).forEach { high, low throws(CodingError) in append(try nibble(high) << 4 | nibble(low)) }
    }
}

private func nibble(_ digit: (offset: Int, element: UInt8)) throws(CodingError) -> UInt8 {
    try UInt8(CodingError.require(Character(Unicode.Scalar(digit.element)).hexDigitValue, or: .unexpectedByte(digit.element, offset: digit.offset)))
}
