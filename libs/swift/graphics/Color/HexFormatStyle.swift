internal import Encoding
public import Foundation
internal import MemberwiseInit

// --- [TYPES] ---------------------------------------------------------------------------

extension PerceptualColor {
    @MemberwiseInit(.public) public struct HexFormatStyle: ParseableFormatStyle, ParseStrategy, Sendable {
        public enum Opacity: String, CaseIterable, Codable, Hashable, Sendable {
            case automatic
            case always
            case never
        }

        public var prefix: String = "#"
        public var isUppercase: Bool = false
        public var opacity: Opacity = .automatic
        public var gamut: Gamut = .sRGB

        public var parseStrategy: Self { self }

        public func format(_ color: PerceptualColor) -> String {
            let bytes = color.bytes(gamut)
            let showsOpacity =
                switch opacity {
                case .automatic: bytes.last != .max
                case .always: true
                case .never: false
                }
            return prefix + bytes.prefix(showsOpacity ? 4 : 3).hexEncodedString(uppercase: isUppercase)
        }

        public func parse(_ text: String) throws(ColorError) -> PerceptualColor {
            switch PerceptualColor(text, after: [prefix, "#"], in: gamut) {
            case let color?: color
            case nil: throw .invalidHex(text)
            }
        }
    }

    public init?(hex: String, gamut: Gamut = .sRGB) { self.init(hex, after: ["#"], in: gamut) }

    private init?(_ text: String, after prefixes: [String], in gamut: Gamut) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let body = trimmed.dropFirst(prefixes.first { prefix in !prefix.isEmpty && trimmed.hasPrefix(prefix) }?.count ?? 0)
        let digits = body.count < 5 ? body.flatMap { digit in [digit, digit] } : Array(body)
        switch Result(catching: { () throws(CodingError) in try [UInt8](hexEncoded: String(digits)) }).map({ bytes in bytes.map { byte in Double(byte) / 255 } }) {
        case .success(let channels) where 3...4 ~= channels.count: self.init(gamut: gamut, encoded: SIMD3(channels[0], channels[1], channels[2]), alpha: channels.count == 4 ? channels[3] : 1)
        case .success, .failure: return nil
        }
    }

    public func formatted<Style: FormatStyle>(_ style: Style) -> Style.FormatOutput where Style.FormatInput == Self { style.format(self) }
}

extension FormatStyle where Self == PerceptualColor.HexFormatStyle { public static var hex: Self { Self() } }
