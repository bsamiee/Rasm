internal import Color
public import Interface
internal import ShadingLayout
public import SwiftUI
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

public indirect enum EffectColor: Hashable, Sendable {
    case stated(Color)
    case light(SIMD4<Float>)
    case theme(any KeyPath<ThemeUniforms, SIMD4<Float>> & Sendable)
    case mixed(Self, Self, share: Float)
    case faded(Self, to: Float)

    public static let white = Self.stated(.white)
    public static let black = Self.stated(.black)
    public static let clear = Self.stated(.clear)
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EffectColor {
    public func opacity(_ opacity: Double) -> Self { .faded(self, to: Float(opacity)) }

    public func displayP3(in context: EffectContext) -> SIMD4<Float> { shown(in: .displayP3, by: context) }

    public func sRGB(in context: EffectContext) -> SIMD4<Float> { shown(in: .sRGB, by: context) }

    internal static func light(_ light: packed_float3, opacity: Float = 1) -> Self { .light(SIMD4(light.x, light.y, light.z, opacity)) }

    internal var stated: [Color] {
        switch self {
        case .stated(let color): [color]
        case .theme, .light: []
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
        case .theme(let token): converted(context.theme[keyPath: token], from: .displayP3)
        case .mixed(let first, let second, let share): simd_mix(first.shown(in: gamut, by: context), second.shown(in: gamut, by: context), SIMD4(repeating: share.unit))
        case .faded(let color, let share): color.shown(in: gamut, by: context).faded(by: share.unit)
        }
    }
}

extension BinaryFloatingPoint { internal var unit: Self { Swift.min(Swift.max(self, 0), 1) } }
