// --- [CONSTANTS] -----------------------------------------------------------------------

private let lowerHexDigits: InlineArray<16, UInt8> = [
    0x30, 0x31, 0x32, 0x33, 0x34, 0x35, 0x36, 0x37,
    0x38, 0x39, 0x61, 0x62, 0x63, 0x64, 0x65, 0x66,
]
private let upperHexDigits: InlineArray<16, UInt8> = [
    0x30, 0x31, 0x32, 0x33, 0x34, 0x35, 0x36, 0x37,
    0x38, 0x39, 0x41, 0x42, 0x43, 0x44, 0x45, 0x46,
]

// --- [OPERATIONS] ----------------------------------------------------------------------

private func hexNibble(_ byte: UInt8) -> UInt8? {
    switch byte {
        case UInt8(ascii: "0")...UInt8(ascii: "9"): byte - UInt8(ascii: "0")
        case UInt8(ascii: "A")...UInt8(ascii: "F"): byte - UInt8(ascii: "A") + 10
        case UInt8(ascii: "a")...UInt8(ascii: "f"): byte - UInt8(ascii: "a") + 10
        default: nil
    }
}

private func encodeHex(_ source: UnsafeBufferPointer<UInt8>, uppercase: Bool) -> String {
    guard !source.isEmpty else { return "" }
    return String(unsafeUninitializedCapacity: source.count * 2) { buffer in
        for index in source.indices {
            let byte = unsafe source[index]
            let high = Int(byte >> 4)
            let low = Int(byte & 0x0F)
            unsafe buffer[index * 2] = uppercase ? upperHexDigits[high] : lowerHexDigits[high]
            unsafe buffer[index * 2 + 1] = uppercase ? upperHexDigits[low] : lowerHexDigits[low]
        }
        return source.count * 2
    }
}

extension Sequence<UInt8> {
    package func hexEncoded(uppercase: Bool = false) -> String {
        if let encoded = withContiguousStorageIfAvailable({ source in unsafe encodeHex(source, uppercase: uppercase) }) {
            return encoded
        }
        let bytes = Array(self)
        return bytes.withUnsafeBufferPointer { source in unsafe encodeHex(source, uppercase: uppercase) }
    }
}

extension RangeReplaceableCollection<UInt8> {
    package init?(hexEncoded text: some StringProtocol) {
        let utf8 = text.utf8
        guard utf8.count.isMultiple(of: 2) else { return nil }
        self.init()
        reserveCapacity(utf8.count / 2)
        var iterator = utf8.makeIterator()
        while let first = iterator.next(), let second = iterator.next() {
            guard let high = hexNibble(first), let low = hexNibble(second) else { return nil }
            append((high << 4) | low)
        }
    }
}
