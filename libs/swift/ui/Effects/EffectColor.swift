internal import Color
internal import ColorUI
internal import Encoding
public import Interface
public import ParametersLayout
internal import Rendering
public import SwiftUI
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

public indirect enum EffectColor: Hashable, Sendable {
    public struct Token: Hashable, Sendable {
        fileprivate let offset: Int

        public init(_ token: KeyPath<ThemeUniforms, SIMD4<Float>>) {
            switch MemoryLayout<ThemeUniforms>.offset(of: token) {
            case let offset?: self.offset = offset
            case nil: preconditionFailure("A theme keeps no color of its own for \(token)")
            }
        }

        fileprivate init(offset: Int) { self.offset = offset }

        fileprivate func color(of theme: ThemeUniforms) -> SIMD4<Float> { withUnsafeBytes(of: theme) { theme in unsafe theme.loadUnaligned(fromByteOffset: offset, as: SIMD4<Float>.self) } }
    }

    case stated(Color)
    case light(SIMD4<Float>)
    case token(Token)
    case mixed(Self, Self, share: Float)
    case faded(Self, to: Float)

    public static let white = Self.stated(.white)
    public static let black = Self.stated(.black)
    public static let clear = Self.stated(.clear)

    public static func theme(_ token: KeyPath<ThemeUniforms, SIMD4<Float>>) -> Self { .token(Token(token)) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EffectColor {
    public func opacity(_ opacity: Double) -> Self { .faded(self, to: Float(opacity)) }

    public func displayP3(in context: EffectContext) -> SIMD4<Float> { shown(in: .displayP3, by: context) }

    public func sRGB(in context: EffectContext) -> SIMD4<Float> { shown(in: .sRGB, by: context) }

    public static func light(_ light: packed_float3, opacity: Float = 1) -> Self { .light(SIMD4(light.x, light.y, light.z, opacity)) }

    internal var stated: [Color] {
        switch self {
        case .stated(let color): [color]
        case .token, .light: []
        case .mixed(let first, let second, _): first.stated + second.stated
        case .faded(let color, _): color.stated
        }
    }

    private func shown(in gamut: Gamut, by context: EffectContext) -> SIMD4<Float> {
        func converted(_ light: SIMD4<Float>, from source: Gamut) -> SIMD4<Float> {
            source == gamut ? light : SIMD4(SIMD3<Float>(source.convert(SIMD3(Double(light.x), Double(light.y), Double(light.z)), to: gamut)), light.w)
        }
        return switch self {
        case .stated(let color): gamut == .sRGB ? context.resolved(color).sRGB : context.resolved(color).displayP3
        case .light(let light): converted(light, from: .sRGB)
        case .token(let token): converted(token.color(of: context.theme), from: .displayP3)
        case .mixed(let first, let second, let share): simd_mix(first.shown(in: gamut, by: context), second.shown(in: gamut, by: context), SIMD4(repeating: share.unit))
        case .faded(let color, let share): color.shown(in: gamut, by: context).faded(by: share.unit)
        }
    }
}

// --- [DESIGNS]

extension EffectColor: Codable {
    private static let theme = RecordLayout(of: ThemeUniforms.self)

    private static let named: KeyValuePairs<String, Color> = [
        "red": .red, "orange": .orange, "yellow": .yellow, "green": .green, "mint": .mint, "teal": .teal, "cyan": .cyan, "blue": .blue, "indigo": .indigo, "purple": .purple, "pink": .pink,
        "brown": .brown, "white": .white, "gray": .gray, "black": .black, "clear": .clear, "primary": .primary, "secondary": .secondary
    ]

    public init(from decoder: any Decoder) throws(any Error) { self = try Self(JSONValue(from: decoder)) }

    public func encode(to encoder: any Encoder) throws(any Error) { try statement.encode(to: encoder) }

    private var statement: JSONValue {
        switch self {
        case .stated(let color):
            Self.named.first { _, named in named == color }.map { name, _ -> JSONValue in .string(name) } ?? Self.stated(EffectContext.ResolvedColor(color.resolvedHDR(in: EnvironmentValues())).sRGB)
        case .light(let light): Self.stated(light)
        case .token(let token): .object(["theme": .string(Self.theme.name(at: token.offset) ?? "")])
        case .mixed(let first, let second, let share): .object(["mixed": .array([first.statement, second.statement]), "share": .stated(share)])
        case .faded(let color, let share): .object(["color": color.statement, "opacity": .stated(share)])
        }
    }

    private static func stated(_ light: SIMD4<Float>) -> JSONValue { .array((0..<4).map { lane in .stated(light[lane]) }) }

    private init(_ stated: JSONValue) throws(RenderingError) {
        let light = stated.list?.compactMap(\.stated).map { lane in Float(lane) } ?? []
        let token = stated["theme"].flatMap { name in Self.theme.offset(of: name.text) }
        let color = Self.named.first { name, _ in stated == .string(name) }?.value
        switch (color, token, light.count, stated["mixed"]?.list, stated["color"]) {
        case (let color?, _, _, _, _): self = .stated(color)
        case (_, let offset?, _, _, _): self = .token(Token(offset: offset))
        case (_, _, 3...4, _, _): self = .light(SIMD4(light[0], light[1], light[2], light.count == 4 ? light[3] : 1))
        case (_, _, _, let pair?, _) where pair.count == 2: self = try .mixed(Self(pair[0]), Self(pair[1]), share: Float(stated["share"]?.stated ?? 0.5))
        case (_, _, _, _, let color?): self = try .faded(Self(color), to: Float(stated["opacity"]?.stated ?? 1))
        case (_, _, _, _, _): throw .refused(.init(.unknown, stating: "\(stated.text) is no color. One is a name, its light in linear Rec.709, a theme, a mix or a fade"))
        }
    }
}

extension BinaryFloatingPoint { internal var unit: Self { Swift.min(Swift.max(self, 0), 1) } }
