public import EffectsLayout
internal import MemberwiseInit
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct StudioSweep: BackgroundEffect {
    public var horizon: Float = 0.55
    public var curve: Float = 0.16
    public var pool: SIMD2<Float> = SIMD2(0.52, 0.66)
    public var radius: Float = 0.48
    public var contact: Float = 0.23
    public var wall: Color = .gray
    public var floor: Color = .white.opacity(0.9)
    public var contactFlattening: Float = 3.2
    public var contactSpread: Float = 0.12
    public var poolBlend: Float = 0.35
    public var mixing: effect_background_mixing = .oklch
    public var grain: effect_background_grain = .hidden

    public var authoredColors: Set<Color> { [wall, floor] }

    public func draw(in frame: EffectFrame) -> EffectDraw {
        let record = effect_background_studio(
            grain: grain, mixing: mixing, pool: pool, horizon: horizon, curve: curve.positive, radius: radius.positive, contact: contact.unit, flattening: contactFlattening.positive,
            spread: contactSpread.positive, blend: poolBlend.unit)
        return EffectDraw(BackgroundFunction.studio, record, colors: [wall, floor].map(frame.context.resolveRGBA))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SurfaceEffect where Self == StudioSweep { public static var studioSweep: Self { Self() } }
