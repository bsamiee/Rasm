private import Containers
public import CoreFoundation
public import CoreText
internal import Encoding
public import Foundation
internal import MemberwiseInit
public import SwiftUI
private import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

private enum TypographyCodingKey: String, CodingKey {
    case styles
    case scale
    case stackingScale
    case largeControlScale
    case minimumPointSize
}

@MemberwiseInit(.public, optionalsDefaultNil: true) public struct Typography: Codable, Hashable, Sendable {
    public enum Role: String, CaseIterable, Codable, CodingKeyRepresentable, Hashable, Sendable {
        case largeTitle
        case title
        case title2
        case title3
        case headline
        case subheadline
        case body
        case callout
        case footnote
        case caption
        case caption2
        case reading
        case code

        public var textStyle: Font.TextStyle {
            switch self {
            case .largeTitle: .largeTitle
            case .title: .title
            case .title2: .title2
            case .title3: .title3
            case .headline: .headline
            case .subheadline: .subheadline
            case .body, .reading, .code: .body
            case .callout: .callout
            case .footnote: .footnote
            case .caption: .caption
            case .caption2: .caption2
            }
        }

        public var defaultPointSize: CGFloat { Font.system(textStyle).resolve(in: EnvironmentValues().fontResolutionContext).pointSize }

        public var design: Font.Design? { self == .code ? .monospaced : nil }
    }

    public enum Face: Codable, Hashable, Sendable {
        private enum CodingKeys: String, CodingKey {
            case system
            case custom
        }

        private enum SystemCodingKeys: CodingKey {}

        private enum CustomCodingKeys: String, CodingKey { case postScriptName }

        case system
        case custom(postScriptName: String)

        public init(from decoder: any Decoder) throws(any Error) {
            try decoder.rejectUnknownKeys(CodingKeys.self)
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            switch fields.allKeys {
            case [.system]:
                try fields.superDecoder(forKey: .system).rejectUnknownKeys(SystemCodingKeys.self)
                self = .system
            case [.custom]:
                let payload = try fields.superDecoder(forKey: .custom)
                try payload.rejectUnknownKeys(CustomCodingKeys.self)
                let custom = try payload.container(keyedBy: CustomCodingKeys.self)
                self = .custom(postScriptName: try custom.decode(String.self, forKey: .postScriptName))
            default: throw DecodingError.dataCorrupted(.init(codingPath: fields.codingPath, debugDescription: "Expected one font face."))
            }
        }
    }

    public enum Weight: Int, CaseIterable, Codable, Hashable, Sendable {
        case ultraLight = 100
        case thin = 200
        case light = 300
        case regular = 400
        case medium = 500
        case semibold = 600
        case bold = 700
        case heavy = 800
        case black = 900

        public var fontWeight: Font.Weight {
            switch self {
            case .ultraLight: .ultraLight
            case .thin: .thin
            case .light: .light
            case .regular: .regular
            case .medium: .medium
            case .semibold: .semibold
            case .bold: .bold
            case .heavy: .heavy
            case .black: .black
            }
        }
    }

    @MemberwiseInit(.public, optionalsDefaultNil: true) public struct Style: Codable, Hashable, Sendable {
        private enum CodingKeys: String, CodingKey {
            case face
            case weight
            case tracking
            case lineHeight
        }

        public var face: Face?
        public var weight: Weight?
        public var tracking: Double?
        public var lineHeight: AttributedString.LineHeight?

        public init(from decoder: any Decoder) throws(any Error) {
            try decoder.rejectUnknownKeys(CodingKeys.self)
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            try self.init(
                face: fields.decodeIfPresent(Face.self, forKey: .face), weight: fields.decodeIfPresent(Weight.self, forKey: .weight), tracking: fields.decodeIfPresent(Double.self, forKey: .tracking),
                lineHeight: fields.decodeIfPresent(AttributedString.LineHeight.self, forKey: .lineHeight))
        }

        func merging(over inherited: Self) -> Self {
            Self(face: face ?? inherited.face, weight: weight ?? inherited.weight, tracking: tracking ?? inherited.tracking, lineHeight: lineHeight ?? inherited.lineHeight)
        }
    }

    public struct Scale: RawRepresentable, Codable, Hashable, Sendable {
        public static let range = 0.85...3
        public let rawValue: Double

        public init?(rawValue: Double) {
            switch rawValue {
            case Self.range: self.rawValue = rawValue
            default: return nil
            }
        }
    }

    private struct Measured: Hashable, Sendable {
        let font: Font
        let context: Font.Context
    }

    private static let measuredFontCache = Mutex(BoundedCache<Measured, (capHeight: CGFloat, lineHeight: CGFloat)>(capacity: 64))

    public var styles: [Role: Style] = [:]
    public var scale: Scale?
    public var stackingScale: Double = 1.4
    public var largeControlScale: Double = 1.2
    public var minimumPointSize: CGFloat = 10

    public init(from decoder: any Decoder) throws(any Error) {
        try decoder.rejectUnknownKeys(TypographyCodingKey.self)
        let fields = try decoder.container(keyedBy: TypographyCodingKey.self)
        self = Self(styles: try fields.decodeIfPresent([Role: Style].self, forKey: .styles) ?? [:], scale: try fields.decodeIfPresent(Scale.self, forKey: .scale))
        stackingScale = try fields.decodeIfPresent(Double.self, forKey: .stackingScale) ?? stackingScale
        largeControlScale = try fields.decodeIfPresent(Double.self, forKey: .largeControlScale) ?? largeControlScale
        minimumPointSize = try fields.decodeIfPresent(CGFloat.self, forKey: .minimumPointSize) ?? minimumPointSize
    }

    public func encode(to encoder: any Encoder) throws(any Error) {
        var fields = encoder.container(keyedBy: TypographyCodingKey.self)
        let standard = Self()
        try fields.encodeIfPresent(styles.isEmpty ? nil : styles, forKey: .styles)
        try fields.encodeIfPresent(scale, forKey: .scale)
        try fields.encodeIfPresent(stackingScale == standard.stackingScale ? nil : stackingScale, forKey: .stackingScale)
        try fields.encodeIfPresent(largeControlScale == standard.largeControlScale ? nil : largeControlScale, forKey: .largeControlScale)
        try fields.encodeIfPresent(minimumPointSize == standard.minimumPointSize ? nil : minimumPointSize, forKey: .minimumPointSize)
    }

    public func merging(over inherited: Self?) -> Self {
        let standard = Self()
        var merged = inherited ?? self
        merged.styles.merge(styles) { inherited, own in own.merging(over: inherited) }
        merged.scale = scale ?? merged.scale
        merged.stackingScale = stackingScale == standard.stackingScale ? merged.stackingScale : stackingScale
        merged.largeControlScale = largeControlScale == standard.largeControlScale ? merged.largeControlScale : largeControlScale
        merged.minimumPointSize = minimumPointSize == standard.minimumPointSize ? merged.minimumPointSize : minimumPointSize
        return merged
    }

    // --- [FONTS]

    public var largeTitle: Font { font(for: .largeTitle) }
    public var title: Font { font(for: .title) }
    public var title2: Font { font(for: .title2) }
    public var title3: Font { font(for: .title3) }
    public var headline: Font { font(for: .headline) }
    public var subheadline: Font { font(for: .subheadline) }
    public var body: Font { font(for: .body) }
    public var callout: Font { font(for: .callout) }
    public var footnote: Font { font(for: .footnote) }
    public var caption: Font { font(for: .caption) }
    public var caption2: Font { font(for: .caption2) }
    public var code: Font { font(for: .code) }

    public func font(for role: Role, inheriting inherited: Font? = nil) -> Font {
        let system = Font.system(role.textStyle, design: role.design)
        let selected: Font =
            switch styles[role]?.face {
            case .custom(let name) where InstalledFonts.shared.isFixedPitch(name).map({ $0 || role != .code }) == true: .custom(name, size: role.defaultPointSize, relativeTo: role.textStyle)
            case .custom, .system: system
            case nil: inherited ?? system
            }
        let weighted = styles[role]?.weight.map { weight in selected.weight(weight.fontWeight) } ?? selected
        return scale.map { weighted.scaled(by: factor(of: role, at: $0)) } ?? weighted
    }

    func factor(of role: Role, at scale: Scale) -> Double { max(scale.rawValue, min(1, minimumPointSize / role.defaultPointSize)) }

    func controlSize(for size: ControlSize) -> ControlSize { size == .regular && (scale?.rawValue ?? 1) >= largeControlScale ? .large : size }

    // --- [METRICS]

    public func opticalCapHeight(for role: Role, in context: Font.Context) -> CGFloat { Self.measured(font(for: role), in: context).capHeight }

    static func capHeight(of font: Font, in context: Font.Context) -> CGFloat { measured(font, in: context).capHeight }

    static func lineHeight(of font: Font, in context: Font.Context) -> CGFloat { measured(font, in: context).lineHeight }

    private static func measured(_ font: Font, in context: Font.Context) -> (capHeight: CGFloat, lineHeight: CGFloat) {
        let key = Measured(font: font, context: context)
        return measuredFontCache.withLock { cache in
            cache.value(forKey: key) {
                let resolved = font.resolve(in: context).ctFont
                return (capHeight: CTFontGetCapHeight(resolved), lineHeight: CTFontGetAscent(resolved) + CTFontGetDescent(resolved))
            }
        }
    }
}

private struct TextRoleModifier: ViewModifier {
    @Environment(\.configuredTheme.typography) private var typography
    @Environment(\.fontResolutionContext) private var context

    let role: Typography.Role

    func body(content: Content) -> some View {
        let (font, style) = (typography.font(for: role), typography.styles[role])
        let tracking = style?.tracking.map { share in CGFloat(share) * font.resolve(in: context).pointSize } ?? 0
        return content.font(font).tracking(tracking).lineHeight(style?.lineHeight)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Decoder {
    func rejectUnknownKeys<Key: CodingKey>(_ keys: Key.Type) throws(any Error) {
        let fields = try container(keyedBy: StringCodingKey.self)
        switch fields.allKeys.first(where: { key in keys.init(stringValue: key.stringValue) == nil }) {
        case let unknown?: throw DecodingError.dataCorruptedError(forKey: unknown, in: fields, debugDescription: "Unsupported theme field")
        case nil: ()
        }
    }
}

extension EnvironmentValues {
    public var prefersStackedText: Bool { dynamicTypeSize.isAccessibilitySize || (configuredTheme.typography.scale?.rawValue ?? 1) >= configuredTheme.typography.stackingScale }
}

extension View { public func textRole(_ role: Typography.Role) -> some View { modifier(TextRoleModifier(role: role)) } }
