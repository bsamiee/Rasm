internal import CoreGraphics
internal import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

internal enum InterfaceMark: String, EffectFunction {
    case scrim = "effect_scrim"
    case loupe = "effect_loupe"
    case level = "effect_level"
    case front = "effect_front"
    case orb = "effect_orb"
    case spotlight = "effect_spotlight"

    var name: String { "\(rawValue)_view" }
    var textureName: String? { rawValue }

    var usage: Shader.UsageType {
        switch self {
        case .scrim, .loupe, .spotlight: .layerEffect
        case .level, .front, .orb: .colorEffect
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension CGFloat {
    internal var unitShare: Float { Float(min(max(0, self), 1)) }
    internal var nonnegative: Float { Float(max(0, self)) }
}
