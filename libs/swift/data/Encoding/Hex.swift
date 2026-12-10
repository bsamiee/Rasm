// --- [OPERATIONS] ----------------------------------------------------------------------

public enum Hex: Sendable {
    // --- [CASE]

    public enum Case: Sendable { case lower, upper }

    // --- [CONSTANTS]

    private static let lowerDigits: InlineArray<16, UInt8> = [
        0x30, 0x31, 0x32, 0x33, 0x34, 0x35, 0x36, 0x37,
        0x38, 0x39, 0x61, 0x62, 0x63, 0x64, 0x65, 0x66,
    ]
    private static let upperDigits: InlineArray<16, UInt8> = [
        0x30, 0x31, 0x32, 0x33, 0x34, 0x35, 0x36, 0x37,
        0x38, 0x39, 0x41, 0x42, 0x43, 0x44, 0x45, 0x46,
    ]

    // --- [CODING]

    public static func encode(_ bytes: some Sequence<UInt8>, letterCase: Case = .lower) -> String {
        let digits =
            switch letterCase {
                case .lower: lowerDigits
                case .upper: upperDigits
            }
        return bytes.withContiguousStorageIfAvailable { buffer in
            unsafe encodeSpan(Span(_unsafeElements: buffer), digits: digits)
        } ?? encodeSpan(Array(bytes).span, digits: digits)
    }

    public static func encode(_ bytes: some Sequence<UInt8>, uppercase: Bool) -> String {
        encode(bytes, letterCase: uppercase ? .upper : .lower)
    }

    private static func encodeSpan(_ source: Span<UInt8>, digits: InlineArray<16, UInt8>) -> String {
        guard !source.isEmpty else { return "" }
        return String(unsafeUninitializedCapacity: source.count * 2) { buffer in
            for index in source.indices {
                let byte = source[index]
                unsafe buffer.initializeElement(at: index * 2, to: digits[Int(byte >> 4)])
                unsafe buffer.initializeElement(at: index * 2 + 1, to: digits[Int(byte & 0x0F)])
            }
            return source.count * 2
        }
    }

    public static func decode<Output: RangeReplaceableCollection<UInt8>>(_ text: some StringProtocol, as _: Output.Type = [UInt8].self) -> Output? {
        let count = text.utf8.count
        guard count.isMultiple(of: 2) else { return nil }
        var decoded = Output()
        decoded.reserveCapacity(count / 2)
        var bytes = text.utf8.makeIterator()
        while let first = bytes.next() {
            guard let high = nibble(first), let low = bytes.next().flatMap(nibble) else { return nil }
            decoded.append((high << 4) | low)
        }
        return decoded
    }

    private static func nibble(_ byte: UInt8) -> UInt8? {
        switch byte {
            case UInt8(ascii: "0")...UInt8(ascii: "9"): byte - UInt8(ascii: "0")
            case UInt8(ascii: "A")...UInt8(ascii: "F"): byte - UInt8(ascii: "A") + 10
            case UInt8(ascii: "a")...UInt8(ascii: "f"): byte - UInt8(ascii: "a") + 10
            default: nil
        }
    }
}
