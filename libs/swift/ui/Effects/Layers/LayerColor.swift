public import Interface
internal import Rendering
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public enum LayerColor: Equatable, Sendable {
    case stated(Color)
    case theme(any KeyPath<ThemeUniforms, SIMD4<Float>> & Sendable)
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension LayerColor {
    internal init(_ color: Color?, or token: any KeyPath<ThemeUniforms, SIMD4<Float>> & Sendable) { self = color.map(Self.stated) ?? .theme(token) }

    internal var authored: Set<Color> {
        switch self {
        case .stated(let color): [color]
        case .theme: []
        }
    }

    internal func stored(in context: EffectContext) -> SIMD4<Float> {
        switch self {
        case .stated(let color): context.resolveRGBA(color)
        case .theme(let token): context.theme[keyPath: token]
        }
    }

    internal func linear(in context: EffectContext) -> SIMD4<Float> {
        switch self {
        case .stated(let color): context.resolveLinearSRGB(color)
        case .theme(let token): EffectContext.convertLinearDisplayP3(context.theme[keyPath: token], to: .extendedLinearSRGB)
        }
    }
}
