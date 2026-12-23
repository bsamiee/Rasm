// --- [OPERATIONS] ----------------------------------------------------------------------

public enum Hex: Sendable {
    public enum Case: Sendable {
        case lower
        case upper
    }

    // --- [ENCODING]

    public static func encode(_ bytes: some Sequence<UInt8>, letterCase: Case = .lower) -> String {
        let alphabeticStart =
            switch letterCase {
            case .lower: UInt8(ascii: "a")
            case .upper: UInt8(ascii: "A")
            }
        return bytes.withContiguousStorageIfAvailable { buffer in unsafe encode(buffer.span, alphabeticStart: alphabeticStart) } ?? encode(Array(bytes).span, alphabeticStart: alphabeticStart)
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

    private static func digit(_ nibble: UInt8, alphabeticStart: UInt8) -> UInt8 { nibble < 10 ? UInt8(ascii: "0") &+ nibble : alphabeticStart &+ (nibble &- 10) }

    // --- [DECODING]

    public static func decode<Output: RangeReplaceableCollection<UInt8>>(_ text: some StringProtocol, as _: Output.Type = [UInt8].self) throws(CodingError) -> Output {
        switch text.utf8.withContiguousStorageIfAvailable({ buffer in Result { () throws(CodingError) -> Output in try unsafe decode(buffer.span) } }) {
        case let decoded?: try decoded.get()
        case nil: try decode(String(text).utf8Span.span)
        }
    }

    private static func decode<Output: RangeReplaceableCollection<UInt8>>(_ source: Span<UInt8>) throws(CodingError) -> Output {
        switch source.count % 2 {
        case 0: Output(try stride(from: 0, to: source.count, by: 2).map { offset throws(CodingError) in try nibble(source, at: offset) << 4 | nibble(source, at: offset + 1) })
        default: throw CodingError(.oddLength(source.count))
        }
    }

    private static func nibble(_ source: Span<UInt8>, at offset: Int) throws(CodingError) -> UInt8 {
        let byte = source[offset]
        return switch (byte, byte | 0x20) {
        case (UInt8(ascii: "0")...UInt8(ascii: "9"), _): byte - UInt8(ascii: "0")
        case (_, UInt8(ascii: "a")...UInt8(ascii: "f")): (byte | 0x20) - UInt8(ascii: "a") + 10
        default: throw CodingError(.unexpectedByte(byte, offset: offset))
        }
    }
}
