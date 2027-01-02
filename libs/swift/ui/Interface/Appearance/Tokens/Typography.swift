public import CasePaths
internal import CoreText
internal import Encoding
public import Foundation
internal import MemberwiseInit
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@dynamicMemberLookup @MemberwiseInit(.public, optionalsDefaultNil: true) public struct Typography: Codable, Hashable, Sendable {
    private enum CodingKeys: String, CodingKey {
        case styles
        case scale
        case ownStackingScale = "stackingScale"
        case ownLargeControlScale = "largeControlScale"
        case ownMinimumPointSize = "minimumPointSize"
    }

    @CasePathable public enum Role: String, CaseIterable, Codable, CodingKeyRepresentable, Hashable, Sendable {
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

        public var textStyle: Font.TextStyle { descriptor.textStyle }

        var descriptor: (textStyle: Font.TextStyle, design: Font.Design?, title: LocalizedStringResource) {
            switch self {
            case .largeTitle: (.largeTitle, nil, .largeTitle)
            case .title: (.title, nil, .title)
            case .title2: (.title2, nil, .title2)
            case .title3: (.title3, nil, .title3)
            case .headline: (.headline, nil, .headline)
            case .subheadline: (.subheadline, nil, .subheadline)
            case .body: (.body, nil, .body)
            case .callout: (.callout, nil, .callout)
            case .footnote: (.footnote, nil, .footnote)
            case .caption: (.caption, nil, .caption)
            case .caption2: (.caption2, nil, .caption2)
            case .reading: (.body, nil, .reading)
            case .code: (.body, .monospaced, .code)
            }
        }

        private static let baseline = EnvironmentValues().fontResolutionContext

        public var defaultPointSize: CGFloat { pointSize(in: Self.baseline) }
        public func pointSize(in context: Font.Context) -> CGFloat { Font.system(textStyle, design: design).resolve(in: context).pointSize }
        public var design: Font.Design? { descriptor.design }
    }

    public enum Face: Codable, Hashable, Sendable {
        case system
        case custom(postScriptName: String)

        public init(from decoder: any Decoder) throws(any Error) {
            try decoder.rejectUnknownKeys(Self.CodingKeys.self)
            let fields = try decoder.container(keyedBy: Self.CodingKeys.self)
            switch fields.allKeys {
            case [.system]:
                try fields.superDecoder(forKey: .system).rejectUnknownKeys(Self.SystemCodingKeys.self)
                self = .system
            case [.custom]:
                let payload = try fields.superDecoder(forKey: .custom)
                try payload.rejectUnknownKeys(Self.CustomCodingKeys.self)
                let custom = try payload.container(keyedBy: Self.CustomCodingKeys.self)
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
        public var face: Face?
        public var weight: Weight?
        public var tracking: Double?
        public var lineHeight: AttributedString.LineHeight?

        public init(from decoder: any Decoder) throws(any Error) {
            try decoder.rejectUnknownKeys(Self.CodingKeys.self)
            let fields = try decoder.container(keyedBy: Self.CodingKeys.self)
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

    public var styles: [Role: Style] = [:]
    public var scale: Scale?
    @Init(.public, label: "stackingScale") var ownStackingScale: Double?
    @Init(.public, label: "largeControlScale") var ownLargeControlScale: Double?
    @Init(.public, label: "minimumPointSize") var ownMinimumPointSize: CGFloat?

    public init(from decoder: any Decoder) throws(any Error) {
        try decoder.rejectUnknownKeys(CodingKeys.self)
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            styles: fields.decodeIfPresent([Role: Style].self, forKey: .styles) ?? [:], scale: fields.decodeIfPresent(Scale.self, forKey: .scale),
            stackingScale: fields.decodeIfPresent(Double.self, forKey: .ownStackingScale), largeControlScale: fields.decodeIfPresent(Double.self, forKey: .ownLargeControlScale),
            minimumPointSize: fields.decodeIfPresent(CGFloat.self, forKey: .ownMinimumPointSize))
    }

    public static let standard: (stackingScale: Double, largeControlScale: Double, minimumPointSize: CGFloat) = (1.4, 1.2, 10)

    public var stackingScale: Double {
        get { ownStackingScale ?? Self.standard.stackingScale }
        set { ownStackingScale = newValue }
    }

    public var largeControlScale: Double {
        get { ownLargeControlScale ?? Self.standard.largeControlScale }
        set { ownLargeControlScale = newValue }
    }

    public var minimumPointSize: CGFloat {
        get { ownMinimumPointSize ?? Self.standard.minimumPointSize }
        set { ownMinimumPointSize = newValue }
    }

    public func encode(to encoder: any Encoder) throws(any Error) {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encodeIfPresent(styles.isEmpty ? nil : styles, forKey: .styles)
        try fields.encodeIfPresent(scale, forKey: .scale)
        try fields.encodeIfPresent(ownStackingScale, forKey: .ownStackingScale)
        try fields.encodeIfPresent(ownLargeControlScale, forKey: .ownLargeControlScale)
        try fields.encodeIfPresent(ownMinimumPointSize, forKey: .ownMinimumPointSize)
    }

    public func merging(over inherited: Self?) -> Self {
        Self(
            styles: (inherited?.styles ?? [:]).merging(styles) { inherited, own in own.merging(over: inherited) }, scale: scale ?? inherited?.scale,
            stackingScale: ownStackingScale ?? inherited?.ownStackingScale, largeControlScale: ownLargeControlScale ?? inherited?.ownLargeControlScale,
            minimumPointSize: ownMinimumPointSize ?? inherited?.ownMinimumPointSize)
    }

    // --- [FONTS]

    public subscript(dynamicMember path: KeyPath<Role.AllCasePaths, AnyCasePath<Role, Void>>) -> Font { font(for: Role.allCasePaths[keyPath: path].embed(())) }

    public func font(for role: Role, inheriting inherited: Font? = nil) -> Font { font(for: role, inheriting: inherited, isFixedPitch: InstalledFonts.shared.isFixedPitch) }

    func font(for role: Role, inheriting inherited: Font? = nil, isFixedPitch: (String) -> Bool?) -> Font {
        let system = Font.system(role.textStyle, design: role.design)
        let selected: Font =
            switch styles[role]?.face {
            case .custom(let name) where isFixedPitch(name).map({ isFixed in isFixed || role != .code }) == true: .custom(name, size: role.defaultPointSize, relativeTo: role.textStyle)
            case .custom, .system: system
            case nil: inherited ?? system
            }
        let weighted = styles[role]?.weight.map { weight in selected.weight(weight.fontWeight) } ?? selected
        let factor = scale?.rawValue ?? 1
        let adjusted = factor < 1 || ownMinimumPointSize != nil ? max(factor, minimumPointSize / role.defaultPointSize) : factor
        return adjusted == 1 ? weighted : weighted.scaled(by: adjusted)
    }

    func controlSize(for size: ControlSize) -> ControlSize { size == .regular && (scale?.rawValue ?? 1) >= largeControlScale ? .large : size }

    // --- [METRICS]

    public func opticalCapHeight(for role: Role, in context: Font.Context) -> CGFloat { Self.capHeight(of: font(for: role), in: context) }

    static func capHeight(of font: Font, in context: Font.Context) -> CGFloat { CTFontGetCapHeight(font.resolve(in: context).ctFont) }

    static func lineHeight(of font: Font, in context: Font.Context) -> CGFloat {
        let resolved = font.resolve(in: context).ctFont
        return CTFontGetAscent(resolved) + CTFontGetDescent(resolved)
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

extension EnvironmentValues {
    public var prefersStackedText: Bool { dynamicTypeSize.isAccessibilitySize || (configuredTheme.typography.scale?.rawValue ?? 1) >= configuredTheme.typography.stackingScale }
}

extension View { public func textRole(_ role: Typography.Role) -> some View { modifier(TextRoleModifier(role: role)) } }

extension AttributedString.LineHeight {
    var title: LocalizedStringResource {
        switch self {
        case .variable: .variable
        case .tight: .tight
        case .normal: .normal
        case .loose: .loose
        default: .custom
        }
    }
}
