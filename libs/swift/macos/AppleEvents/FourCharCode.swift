internal import Encoding
internal import Foundation

// --- [OPERATIONS] ----------------------------------------------------------------------

extension FixedWidthInteger where Self: UnsignedInteger {
    public init?(codeString text: String) {
        let width = Self.bitWidth / 8
        let hex: [UInt8]? = text.utf8.count == 2 + 2 * width && text.hasPrefix("0x") ? Hex.decode(text.dropFirst(2)) : nil
        switch hex ?? (text.unicodeScalars.count == width ? text.data(using: .macOSRoman).map { data in [UInt8](data) } : nil) {
            case .some(let bytes) where bytes.count == width: self = bytes.reduce(0) { code, byte in code << 8 | Self(byte) }
            case .some, .none: return nil
        }
    }

    public var codeString: String {
        let bytes = stride(from: Self.bitWidth - 8, through: 0, by: -8).map { shift in UInt8(truncatingIfNeeded: self >> shift) }
        return (bytes.contains { byte in byte < 0x20 || byte == 0x7F } ? nil : String(bytes: bytes, encoding: .macOSRoman)) ?? "0x" + Hex.encode(bytes, uppercase: true)
    }
}
