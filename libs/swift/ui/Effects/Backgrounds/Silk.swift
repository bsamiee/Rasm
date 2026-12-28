public import EffectsLayout
internal import MemberwiseInit
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct Silk: BackgroundEffect {
    public var colors: [Color] = [.indigo.opacity(0.8), .blue.opacity(0.92)]
    public var mixing: effect_background_mixing = .oklch
    public var grain: effect_background_grain = .hidden
    public var scale: Float = 8
    public var angle: Angle = .degrees(22)
    public var folds: Float = 0.4
    public var speed: Float = 0.16
    public var wide: effect_background_bend = effect_background_bend(depth: 0.36, rate: 1.6, drift: 0.19)
    public var narrow: effect_background_bend = effect_background_bend(depth: 1.7, rate: 3.2, drift: 0.15)
    public var seed: UInt32 = 0
    public var contrast: Float = 0.8
    public var sheen: Float = 0.55
    public var highlight: Float = 0.42
    public var highlightLimit: Float = 0.55
    public var ambient: Float = 0.76
    public var lightDirection: SIMD3<Float> = SIMD3(-0.32, -0.22, 0.91)
    public var lightRadius: Angle = .radians(0.45)
    public var roughness: Float = 0.41
    public var anisotropy: Float = 0.68

    public var drivers: EffectDriver { speed != 0 ? .clock : [] }
    public var authoredColors: Set<Color> { Set(colors) }

    public func draw(in frame: EffectFrame) -> EffectDraw {
        let stops = colors.isEmpty ? [.clear] : Array(colors.prefix(Int(effect_background_most_colors)))
        let record = effect_background_silk(
            grain: grain, mixing: mixing, colors: UInt32(stops.count),
            lamp: packed_float4(x: lightDirection.x, y: lightDirection.y, z: lightDirection.z, w: min(max(Float(lightRadius.radians), 0), .pi / 2)), scale: scale.positive, angle: Float(angle.radians),
            folds: max(folds, 0), sheen: sheen.unit, highlight: max(highlight, 0), phase: Float(frame.context.cycle(Double(speed) / (2 * .pi))), seed: seed, wide: wide, narrow: narrow,
            roughness: roughness.unit, anisotropy: min(max(anisotropy, -1), 1), ambient: max(ambient, 0), limit: max(highlightLimit, 0), contrast: contrast.unit)
        return EffectDraw(BackgroundFunction.silk, record, colors: stops.map(frame.context.resolveRGBA))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension effect_background_bend { public static func == (left: Self, right: Self) -> Bool { identical(left, right) } }

extension SurfaceEffect where Self == Silk {
    public static var silk: Self { Self() }
    public static var foldedColor: Self { Self(mixing: .encoded, folds: 0, contrast: 1, sheen: 0, highlight: 0, ambient: 1) }
}
