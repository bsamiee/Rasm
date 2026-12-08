import AppKit
import CoreFoundation
public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

public struct InterfaceTypography: Codable, Sendable, Equatable {
    // --- [PREFERENCES]

    public enum Role: String, Codable, CodingKeyRepresentable, Sendable {
        case heading
        case reading
        case code

        fileprivate var textStyle: Font.TextStyle {
            switch self {
                case .heading: .headline
                case .reading, .code: .body
            }
        }
    }

    public enum Face: Codable, Sendable, Equatable {
        case system
        case custom(postScriptName: String)

        private enum CodingKeys: CodingKey {
            case system
            case custom
        }

        private enum SystemCodingKeys: CodingKey {}

        private enum CustomCodingKeys: CodingKey {
            case postScriptName
        }

        public init(from decoder: any Decoder) throws {
            try validateThemeFields(CodingKeys.self, in: decoder)
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            switch fields.allKeys {
                case [.system]:
                    try validateThemeFields(SystemCodingKeys.self, in: fields.superDecoder(forKey: .system))
                    self = .system
                case [.custom]:
                    let payload = try fields.superDecoder(forKey: .custom)
                    try validateThemeFields(CustomCodingKeys.self, in: payload)
                    let custom = try payload.container(keyedBy: CustomCodingKeys.self)
                    self = .custom(postScriptName: try custom.decode(String.self, forKey: .postScriptName))
                default:
                    throw DecodingError.dataCorrupted(.init(codingPath: fields.codingPath, debugDescription: "Expected one font face."))
            }
        }
    }

    public struct Scale: RawRepresentable, Codable, Sendable, Equatable {
        public static let range = 0.9...1.3
        public let rawValue: Double

        public init?(rawValue: Double) {
            guard Self.range.contains(rawValue) else { return nil }
            self.rawValue = rawValue
        }
    }

    public var faces: [Role: Face]
    public var scale: Scale?

    public init(faces: [Role: Face] = [:], scale: Scale? = nil) {
        self.faces = faces
        self.scale = scale
    }

    public init(from decoder: any Decoder) throws {
        try validateThemeFields(CodingKeys.self, in: decoder)
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            faces: try fields.decodeIfPresent([Role: Face].self, forKey: .faces) ?? [:],
            scale: try fields.decodeIfPresent(Scale.self, forKey: .scale),
        )
    }

    func merging(over inherited: Self?) -> Self {
        guard let inherited else { return self }
        return Self(faces: inherited.faces.merging(faces) { _, face in face }, scale: scale ?? inherited.scale)
    }

    // --- [FONTS]

    private static let referenceContext: Font.Context = {
        var environment = EnvironmentValues()
        environment.dynamicTypeSize = .large
        return environment.fontResolutionContext
    }()

    public var heading: Font { font(for: .heading) }
    public var code: Font { font(for: .code) }

    public func reading(in inherited: Font?) -> Font? {
        faces[.reading] == nil && (scale?.rawValue ?? 1) == 1 ? inherited : font(for: .reading, inheriting: inherited)
    }

    private func font(for role: Role, inheriting inherited: Font? = nil) -> Font {
        let style = role.textStyle
        let semantic = Font.system(style, design: role == .code ? .monospaced : nil)
        let choice = faces[role]
        let selected =
            if case .custom(let name) = choice,
                let font = NSFont(name: name, size: semantic.resolve(in: Self.referenceContext).pointSize),
                font.fontName == name,
                role != .code || font.isFixedPitch
            {
                Font.custom(font.fontName, size: font.pointSize, relativeTo: style)
            } else {
                choice == nil ? inherited ?? semantic : semantic
            }
        guard let scale, scale.rawValue != 1 else { return selected }
        return selected.scaled(by: CGFloat(scale.rawValue))
    }
}

public struct InterfaceTheme: Sendable, Equatable {
    public var colors: InterfacePalette
    public var metrics: InterfaceMetrics
    public var typography: InterfaceTypography

    public init(
        colors: InterfacePalette = InterfacePalette(),
        metrics: InterfaceMetrics = InterfaceMetrics(),
        typography: InterfaceTypography = InterfaceTypography(),
    ) {
        self.colors = colors
        self.metrics = metrics
        self.typography = typography
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

extension EnvironmentValues {
    @Entry public fileprivate(set) var interfaceTheme = InterfaceTheme()
}

extension View {
    public func interfaceTheme(_ theme: InterfaceTheme) -> some View {
        transformEnvironment(\.interfaceTheme) { inherited in
            var scoped = theme
            scoped.colors.accentOverride = theme.colors.accentOverride ?? inherited.colors.accentOverride
            inherited = scoped
        }
    }
}
