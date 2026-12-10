// --- [OPERATIONS] ----------------------------------------------------------------------

public enum Hex: Sendable {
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

    public static func encode(_ bytes: some Sequence<UInt8>, uppercase: Bool = false) -> String {
        let source = Array(bytes)
        guard !source.isEmpty else { return "" }
        let digits = uppercase ? upperDigits : lowerDigits
        let utf8 = [UInt8](capacity: source.count * 2) { span in
            source.forEach { byte in
                span.append(digits[Int(byte >> 4)])
                span.append(digits[Int(byte & 0x0F)])
            }
        }
        return String(decoding: utf8, as: UTF8.self)
    }

    public static func decode<Output: RangeReplaceableCollection<UInt8>>(_ text: some StringProtocol, as _: Output.Type = [UInt8].self) -> Output? {
        let nibbles = text.utf8.compactMap(nibble)
        guard nibbles.count == text.utf8.count, nibbles.count.isMultiple(of: 2) else { return nil }
        return Output(stride(from: 0, to: nibbles.count, by: 2).lazy.map { index in (nibbles[index] << 4) | nibbles[index + 1] })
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
