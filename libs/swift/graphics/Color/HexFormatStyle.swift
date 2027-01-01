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
            let bytes = color.encodedBytes(gamut)
            let showsOpacity =
                switch opacity {
                case .automatic: bytes[3] != .max
                case .always: true
                case .never: false
                }
            return prefix + bytes.span.extracting(droppingLast: showsOpacity ? 0 : 1).hexEncodedString(uppercase: isUppercase)
        }

        public func parse(_ text: String) throws(ColorError) -> PerceptualColor {
            switch PerceptualColor(text, after: prefix, in: gamut) {
            case let color?: color
            case nil: throw .invalidHex(text)
            }
        }
    }

    public init?(hex: String, gamut: Gamut = .sRGB) { self.init(hex, after: "#", in: gamut) }

    private init?(_ text: String, after prefix: String, in gamut: Gamut) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let offset =
            switch trimmed.first {
            case _ where !prefix.isEmpty && trimmed.hasPrefix(prefix): prefix.count
            case "#": 1
            default: 0
            }
        let body = trimmed.dropFirst(offset)
        let digits: Substring
        switch body.utf8.count {
        case 3, 4: digits = Substring(body.lazy.flatMap { repeatElement($0, count: 2) })
        case 6, 8: digits = body
        default: return nil
        }
        switch try? [UInt8](hexEncoded: digits) {
        case let bytes?: self.init(gamut: gamut, encodedBytes: SIMD3(bytes.prefix(3)), alpha: bytes.dropFirst(3).first ?? .max)
        case nil: return nil
        }
    }

    public func formatted<Style: FormatStyle>(_ style: Style) -> Style.FormatOutput where Style.FormatInput == Self { style.format(self) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension FormatStyle where Self == PerceptualColor.HexFormatStyle { public static var hex: Self { Self() } }
