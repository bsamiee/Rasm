// --- [MODELS] --------------------------------------------------------------------------

package struct Hex: Equatable, Hashable, Sendable {
    // --- [CONSTANTS]

    private static let lowerDigits: InlineArray<16, UInt8> = [
        0x30, 0x31, 0x32, 0x33, 0x34, 0x35, 0x36, 0x37,
        0x38, 0x39, 0x61, 0x62, 0x63, 0x64, 0x65, 0x66,
    ]
    private static let upperDigits: InlineArray<16, UInt8> = [
        0x30, 0x31, 0x32, 0x33, 0x34, 0x35, 0x36, 0x37,
        0x38, 0x39, 0x41, 0x42, 0x43, 0x44, 0x45, 0x46,
    ]

    // --- [STATE]

    package let uppercase: Bool

    package init(uppercase: Bool = false) {
        self.uppercase = uppercase
    }

    // --- [CODING]

    package func encode(_ bytes: some Sequence<UInt8>) -> String {
        if let encoded = bytes.withContiguousStorageIfAvailable({ source in unsafe Self.encodeBuffer(source, uppercase: uppercase) }) {
            return encoded
        }
        let contiguous = Array(bytes)
        return contiguous.withUnsafeBufferPointer { source in unsafe Self.encodeBuffer(source, uppercase: uppercase) }
    }

    package static func encode(_ bytes: some Sequence<UInt8>, uppercase: Bool = false) -> String {
        Self(uppercase: uppercase).encode(bytes)
    }

    package static func decode<Output: RangeReplaceableCollection<UInt8>>(_ text: some StringProtocol, as _: Output.Type = [UInt8].self) -> Output? {
        let utf8 = text.utf8
        guard utf8.count.isMultiple(of: 2) else { return nil }
        var output = Output()
        output.reserveCapacity(utf8.count / 2)
        var iterator = utf8.makeIterator()
        while let first = iterator.next(), let second = iterator.next() {
            guard let high = nibble(first), let low = nibble(second) else { return nil }
            output.append((high << 4) | low)
        }
        return output
    }

    private static func nibble(_ byte: UInt8) -> UInt8? {
        switch byte {
            case UInt8(ascii: "0")...UInt8(ascii: "9"): byte - UInt8(ascii: "0")
            case UInt8(ascii: "A")...UInt8(ascii: "F"): byte - UInt8(ascii: "A") + 10
            case UInt8(ascii: "a")...UInt8(ascii: "f"): byte - UInt8(ascii: "a") + 10
            default: nil
        }
    }

    private static func encodeBuffer(_ source: UnsafeBufferPointer<UInt8>, uppercase: Bool) -> String {
        guard !source.isEmpty else { return "" }
        let digits = uppercase ? upperDigits : lowerDigits
        return String(unsafeUninitializedCapacity: source.count * 2) { buffer in
            for index in source.indices {
                let byte = unsafe source[index]
                unsafe buffer[index * 2] = digits[Int(byte >> 4)]
                unsafe buffer[index * 2 + 1] = digits[Int(byte & 0x0F)]
            }
            return source.count * 2
        }
    }
}
