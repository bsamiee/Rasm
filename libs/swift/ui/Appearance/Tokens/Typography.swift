public import CoreFoundation
private import CoreText
internal import Foundation
public import SwiftUI
private import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

private enum TypographyCodingKey: String, CodingKey {
    case faces
    case scale
}

private struct AnyCodingKey: CodingKey {
    let stringValue: String
    var intValue: Int? { nil }

    init(stringValue: String) { self.stringValue = stringValue }
    init?(intValue _: Int) { nil }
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
            switch self {
                case .largeTitle: 26.0
                case .title: 22.0
                case .title2: 17.0
                case .title3: 15.0
                case .headline, .body, .reading, .code: 13.0
                case .callout: 12.0
                case .subheadline: 11.0
                case .footnote, .caption, .caption2: 10.0
            }
        }

        public var design: Font.Design? {
            self == .code ? .monospaced : nil
        }
    }

    public enum Face: Codable, Hashable, Sendable {
        case system
        case custom(postScriptName: String)

        private enum CodingKeys: String, CodingKey {
            case system
            case custom
        }

        private enum SystemCodingKeys: CodingKey {}

        private enum CustomCodingKeys: String, CodingKey {
            case postScriptName
        }

        public init(from decoder: any Decoder) throws {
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
                default:
                    throw DecodingError.dataCorrupted(.init(codingPath: fields.codingPath, debugDescription: "Expected one font face."))
            }
        }
    }

    public struct Scale: RawRepresentable, Codable, Hashable, Sendable {
        public static let range = 0.85...1.5
        public let rawValue: Double

        public init?(rawValue: Double) {
            guard Self.range.contains(rawValue) else { return nil }
            self.rawValue = rawValue
        }
    }

    // --- [STORAGE]

    public var faces: [Role: Face]
    public var scale: Scale?

    public init(faces: [Role: Face] = [:], scale: Scale? = nil) {
        self.faces = faces
        self.scale = scale
    }

    public init(from decoder: any Decoder) throws {
        try decoder.rejectUnknownKeys(TypographyCodingKey.self)
        let fields = try decoder.container(keyedBy: TypographyCodingKey.self)
        self.init(
            faces: try fields.decodeIfPresent([Role: Face].self, forKey: .faces) ?? [:],
            scale: try fields.decodeIfPresent(Scale.self, forKey: .scale),
        )
    }

    public func encode(to encoder: any Encoder) throws {
        var fields = encoder.container(keyedBy: TypographyCodingKey.self)
        if !faces.isEmpty { try fields.encode(faces, forKey: .faces) }
        try fields.encodeIfPresent(scale, forKey: .scale)
    }

    public func merging(over inherited: Self?) -> Self {
        guard let inherited else { return self }
        return Self(
            faces: inherited.faces.merging(faces) { _, child in child },
            scale: scale ?? inherited.scale,
        )
    }

    // --- [FONTS]

    private static let validatedFontCache = Mutex<[String: (matches: Bool, fixedPitch: Bool)]>([:])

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

    public func reading(in inherited: Font?) -> Font? {
        faces[.reading] == nil && (scale?.rawValue ?? 1.0) == 1.0 ? inherited : font(for: .reading, inheriting: inherited)
    }

    public func font(for role: Role, inheriting inherited: Font? = nil) -> Font {
        let style = role.textStyle
        let semantic = Font.system(style, design: role.design)
        let choice = faces[role]
        let selected: Font =
            switch choice {
                case .custom(let name):
                    Self.validatedFont(named: name, for: role)
                        .map { validated in Font.custom(validated, size: role.defaultPointSize, relativeTo: style) }
                        ?? semantic
                case .system:
                    semantic
                case nil:
                    inherited ?? semantic
            }
        guard let scale, scale.rawValue != 1.0 else { return selected }
        return selected.scaled(by: CGFloat(scale.rawValue))
    }

    public func opticalCapHeight(for role: Role, in context: Font.Context) -> CGFloat {
        let resolved = font(for: role).resolve(in: context)
        return CTFontGetCapHeight(resolved.ctFont)
    }

    private static func validatedFont(named postScriptName: String, for role: Role) -> String? {
        guard !postScriptName.isEmpty else { return nil }
        let validation =
            validatedFontCache.withLock { cache in cache[postScriptName] }
            ?? {
                let candidate = CTFontCreateWithName(postScriptName as CFString, 0, nil)
                let result = (
                    matches: CTFontCopyPostScriptName(candidate) as String == postScriptName,
                    fixedPitch: CTFontGetSymbolicTraits(candidate).contains(.traitMonoSpace),
                )
                validatedFontCache.withLock { cache in cache[postScriptName] = result }
                return result
            }()
        return validation.matches && (role != .code || validation.fixedPitch) ? postScriptName : nil
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Decoder {
    func rejectUnknownKeys<Key: CodingKey>(_ keys: Key.Type) throws {
        let fields = try container(keyedBy: AnyCodingKey.self)
        if let unknown = fields.allKeys.first(where: { field in keys.init(stringValue: field.stringValue) == nil }) {
            throw DecodingError.dataCorruptedError(forKey: unknown, in: fields, debugDescription: "Unsupported theme field")
        }
    }
}
