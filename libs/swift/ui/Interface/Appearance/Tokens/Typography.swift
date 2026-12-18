private import AppKit
private import Containers
public import CoreFoundation
private import CoreText
internal import Encoding
public import SwiftUI
private import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

private enum TypographyCodingKey: String, CodingKey {
    case faces
    case scale
}

// --- [MODELS] --------------------------------------------------------------------------

public struct Typography: Codable, Hashable, Sendable {
    // --- [ROLES]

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

        public var defaultPointSize: CGFloat {
            let native: NSFont.TextStyle =
                switch self {
                case .largeTitle: .largeTitle
                case .title: .title1
                case .title2: .title2
                case .title3: .title3
                case .headline: .headline
                case .subheadline: .subheadline
                case .body, .reading, .code: .body
                case .callout: .callout
                case .footnote: .footnote
                case .caption: .caption1
                case .caption2: .caption2
                }
            return NSFont.preferredFont(forTextStyle: native, options: [:]).pointSize
        }

        public var design: Font.Design? { self == .code ? .monospaced : nil }
    }

    public enum Face: Codable, Hashable, Sendable {
        case system
        case custom(postScriptName: String)

        private enum CodingKeys: String, CodingKey {
            case system
            case custom
        }

        private enum SystemCodingKeys: CodingKey {}

        private enum CustomCodingKeys: String, CodingKey { case postScriptName }

        public init(from decoder: any Decoder) throws(DecodingError) {
            self = try DecodingError.converting(at: decoder.codingPath) {
                try decoder.rejectUnknownKeys(CodingKeys.self)
                let fields = try decoder.container(keyedBy: CodingKeys.self)
                switch fields.allKeys {
                case [.system]:
                    try fields.superDecoder(forKey: .system).rejectUnknownKeys(SystemCodingKeys.self)
                    return .system
                case [.custom]:
                    let payload = try fields.superDecoder(forKey: .custom)
                    try payload.rejectUnknownKeys(CustomCodingKeys.self)
                    let custom = try payload.container(keyedBy: CustomCodingKeys.self)
                    return .custom(postScriptName: try custom.decode(String.self, forKey: .postScriptName))
                default: throw DecodingError.dataCorrupted(.init(codingPath: fields.codingPath, debugDescription: "Expected one font face."))
                }
            }
        }
    }

    public struct Scale: RawRepresentable, Codable, Hashable, Sendable {
        public static let range = 0.85...1.5
        public let rawValue: Double

        public init?(rawValue: Double) {
            switch rawValue {
            case Self.range: self.rawValue = rawValue
            default: return nil
            }
        }
    }

    // --- [STORAGE]

    public var faces: [Role: Face]
    public var scale: Scale?

    public init(faces: [Role: Face] = [:], scale: Scale? = nil) {
        self.faces = faces
        self.scale = scale
    }

    public init(from decoder: any Decoder) throws(DecodingError) {
        self = try DecodingError.converting(at: decoder.codingPath) {
            try decoder.rejectUnknownKeys(TypographyCodingKey.self)
            let fields = try decoder.container(keyedBy: TypographyCodingKey.self)
            return Self(faces: try fields.decodeIfPresent([Role: Face].self, forKey: .faces) ?? [:], scale: try fields.decodeIfPresent(Scale.self, forKey: .scale))
        }
    }

    public func encode(to encoder: any Encoder) throws(EncodingError) {
        try EncodingError.converting(self, at: encoder.codingPath) {
            var fields = encoder.container(keyedBy: TypographyCodingKey.self)
            try fields.encodeIfPresent(faces.isEmpty ? nil : faces, forKey: .faces)
            try fields.encodeIfPresent(scale, forKey: .scale)
        }
    }

    public func merging(over inherited: Self?) -> Self { inherited.map { parent in Self(faces: parent.faces.merging(faces) { _, child in child }, scale: scale ?? parent.scale) } ?? self }

    // --- [FONTS]

    private struct Measured: Hashable, Sendable {
        let font: Font
        let context: Font.Context
    }

    private static let validatedFontCache = Mutex(BoundedCache<String, (matches: Bool, fixedPitch: Bool)>(capacity: 256))
    private static let measuredFontCache = Mutex(BoundedCache<Measured, (capHeight: CGFloat, lineHeight: CGFloat)>(capacity: 64))
    private static let resolvedFontCache = Mutex(BoundedCache<Typography, [Role: Font]>(capacity: 32))
    private static let rolePointSizes: [Role: CGFloat] = Dictionary(uniqueKeysWithValues: Role.allCases.map { role in (role, role.defaultPointSize) })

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
    public var heading: Font { font(for: .headline) }
    public var code: Font { font(for: .code) }

    public func reading(in inherited: Font?) -> Font? { faces[.reading] == nil && (scale?.rawValue ?? 1.0) == 1.0 ? inherited : font(for: .reading, inheriting: inherited) }

    public func font(for role: Role, inheriting inherited: Font? = nil) -> Font {
        switch inherited {
        case nil: resolvedRoleFonts()[role] ?? buildFont(for: role, inheriting: nil)
        case let base?: buildFont(for: role, inheriting: base)
        }
    }

    private func resolvedRoleFonts() -> [Role: Font] {
        Self.resolvedFontCache.withLock { cache in
            cache.touch(self)
                ?? {
                    let resolved = Dictionary(uniqueKeysWithValues: Role.allCases.map { role in (role, buildFont(for: role, inheriting: nil)) })
                    cache[self] = resolved
                    return resolved
                }()
        }
    }

    private func buildFont(for role: Role, inheriting inherited: Font?) -> Font {
        let style = role.textStyle
        let semantic = Font.system(style, design: role.design)
        let choice = faces[role]
        let selected: Font =
            switch choice {
            case .custom(let name):
                Self.validatedFont(named: name, for: role).map { validated in
                    Font.custom(validated, size: Self.rolePointSizes[role] ?? role.defaultPointSize, relativeTo: style)
                } ?? semantic
            case .system: semantic
            case nil: inherited ?? semantic
            }
        return switch scale?.rawValue {
        case nil, 1: selected
        case let factor?: selected.scaled(by: CGFloat(factor))
        }
    }

    public func opticalCapHeight(for role: Role, in context: Font.Context) -> CGFloat { Self.measured(font(for: role), in: context).capHeight }

    static func capHeight(of font: Font, in context: Font.Context) -> CGFloat { measured(font, in: context).capHeight }

    static func lineHeight(of font: Font, in context: Font.Context) -> CGFloat { measured(font, in: context).lineHeight }

    private static func measured(_ font: Font, in context: Font.Context) -> (capHeight: CGFloat, lineHeight: CGFloat) {
        let key = Measured(font: font, context: context)
        return measuredFontCache.withLock { cache in
            cache.touch(key)
                ?? {
                    let resolved = font.resolve(in: context).ctFont
                    let result = (capHeight: CTFontGetCapHeight(resolved), lineHeight: CTFontGetAscent(resolved) + CTFontGetDescent(resolved))
                    cache[key] = result
                    return result
                }()
        }
    }

    private static func validatedFont(named postScriptName: String, for role: Role) -> String? {
        let validation =
            postScriptName.isEmpty
            ? nil
            : validatedFontCache.withLock { cache in
                cache.touch(postScriptName)
                    ?? {
                        let candidate = CTFontCreateWithName(postScriptName as CFString, 0, nil)
                        let result = (matches: CTFontCopyPostScriptName(candidate) as String == postScriptName, fixedPitch: CTFontGetSymbolicTraits(candidate).contains(.traitMonoSpace))
                        cache[postScriptName] = result
                        return result
                    }()
            }
        return validation.flatMap { result in result.matches && (role != .code || result.fixedPitch) ? postScriptName : nil }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Decoder {
    func rejectUnknownKeys<Key: CodingKey>(_ keys: Key.Type) throws(DecodingError) {
        let fields = try DecodingError.converting(at: codingPath) { try container(keyedBy: StringCodingKey.self) }
        switch fields.allKeys.first(where: { key in keys.init(stringValue: key.stringValue) == nil }) {
        case let unknown?: throw DecodingError.dataCorruptedError(forKey: unknown, in: fields, debugDescription: "Unsupported theme field")
        case nil: ()
        }
    }
}
