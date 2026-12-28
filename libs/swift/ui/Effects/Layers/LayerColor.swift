public import Interface
internal import Rendering
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public indirect enum LayerColor: Equatable, Sendable {
    case stated(Color)
    case theme(any KeyPath<ThemeUniforms, SIMD4<Float>> & Sendable)
    case mixed(Self, Self, share: Float)
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension LayerColor {
    internal init(_ color: Color?, or token: any KeyPath<ThemeUniforms, SIMD4<Float>> & Sendable) { self = color.map(Self.stated) ?? .theme(token) }

    internal var authored: Set<Color> {
        switch self {
        case .stated(let color): [color]
        case .theme: []
        case .mixed(let first, let second, _): first.authored.union(second.authored)
        }
    }

    internal func stored(in context: EffectContext) -> SIMD4<Float> {
        switch self {
        case .stated(let color): context.resolveRGBA(color)
        case .theme(let token): context.theme[keyPath: token]
        case .mixed(let first, let second, let share): Self.mixed(first.stored(in: context), second.stored(in: context), share)
        }
    }

    internal func linear(in context: EffectContext) -> SIMD4<Float> {
        switch self {
        case .stated(let color): context.resolveLinearSRGB(color)
        case .theme(let token): EffectContext.convertLinearDisplayP3(context.theme[keyPath: token], to: .extendedLinearSRGB)
        case .mixed(let first, let second, let share): Self.mixed(first.linear(in: context), second.linear(in: context), share)
        }
    }

    private static func mixed(_ first: SIMD4<Float>, _ second: SIMD4<Float>, _ share: Float) -> SIMD4<Float> { first + (second - first) * min(max(share, 0), 1) }
}
