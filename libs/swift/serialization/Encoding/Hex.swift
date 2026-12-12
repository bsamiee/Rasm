// --- [OPERATIONS] ----------------------------------------------------------------------

public enum Hex: Sendable {
    // --- [CASE]

    public enum Case: Sendable { case lower, upper }

    // --- [ERRORS]

    private enum InvalidHex: Error { case digit }

    // --- [CODING]

    public static func encode(_ bytes: some Sequence<UInt8>, letterCase: Case = .lower) -> String {
        let alphabeticStart =
            switch letterCase {
            case .lower: UInt8(ascii: "a")
            case .upper: UInt8(ascii: "A")
            }
        return bytes.withContiguousStorageIfAvailable { buffer in unsafe encode(buffer.span, alphabeticStart: alphabeticStart) } ?? encode(Array(bytes).span, alphabeticStart: alphabeticStart)
    }

    public static func decode<Output: RangeReplaceableCollection<UInt8>>(_ text: some StringProtocol, as _: Output.Type = [UInt8].self) -> Output? {
        text.utf8.withContiguousStorageIfAvailable { buffer -> Output? in unsafe decode(buffer.span) } ?? decode(String(text).utf8Span.span)
    }

    private static func encode(_ source: Span<UInt8>, alphabeticStart: UInt8) -> String {
        let count = source.count * 2
        return String(unsafeUninitializedCapacity: count) { buffer in
            source.indices.forEach { index in
                let byte = source[index]
                unsafe buffer.initializeElement(at: index * 2, to: digit(byte >> 4, alphabeticStart: alphabeticStart))
                unsafe buffer.initializeElement(at: index * 2 + 1, to: digit(byte & 0x0F, alphabeticStart: alphabeticStart))
            }
            return count
        }
    }

    private static func decode<Output: RangeReplaceableCollection<UInt8>>(_ source: Span<UInt8>) -> Output? {
        switch source.count % 2 {
        case 0:
            var decoded = Output()
            decoded.reserveCapacity(source.count / 2)
            do {
                try stride(from: 0, to: source.count, by: 2).forEach { index in decoded.append(try (nibble(source[index]) << 4) | nibble(source[index + 1])) }
                return decoded
            } catch { return nil }
        default: return nil
        }
    }

    private static func digit(_ nibble: UInt8, alphabeticStart: UInt8) -> UInt8 { nibble < 10 ? UInt8(ascii: "0") &+ nibble : alphabeticStart &+ (nibble &- 10) }

    private static func nibble(_ byte: UInt8) throws(InvalidHex) -> UInt8 {
        switch byte | 0x20 {
        case UInt8(ascii: "0")...UInt8(ascii: "9"): byte - UInt8(ascii: "0")
        case UInt8(ascii: "a")...UInt8(ascii: "f"): (byte | 0x20) - UInt8(ascii: "a") + 10
        default: throw .digit
        }
    }
}
