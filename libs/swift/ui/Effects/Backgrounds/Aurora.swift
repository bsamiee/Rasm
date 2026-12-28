public import EffectsLayout
internal import MemberwiseInit
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct Aurora: BackgroundEffect {
    public var speed: Float = 0.24
    public var altitude: Float = 0.67
    public var height: Float = 0.19
    public var folds: Float = 3.8
    public var intensity: Float = 0.6
    public var sky: Color = .black
    public var lower: Color = .mint
    public var upper: Color = .indigo
    public var seed: UInt32 = 0
    public var curtains: Int = 4
    public var spacing: Float = 0.06
    public var noise: Float = 0.19
    public var ripple: Float = 0.02
    public var hem: ClosedRange<Float> = -0.008...0.012
    public var drift: Float = 0.23
    public var attenuation: Float = 0.55
    public var rippleRate: Float = 1.27
    public var flow: Float = 0.21
    public var rays: Float = 6
    public var rayDepth: Float = 0.88
    public var octaves: Octaves = .init(detail: 2, roughness: 0.52, lacunarity: 2.13)
    public var mixing: effect_background_mixing = .oklch

    public var drivers: EffectDriver { speed != 0 ? .clock : [] }
    public var authoredColors: Set<Color> { [sky, lower, upper] }

    public func draw(in frame: EffectFrame) -> EffectDraw {
        let record = effect_background_curtains(
            altitude: altitude, height: height.positive, folds: max(folds, 0), intensity: max(intensity, 0), phase: Float(frame.context.cycle(Double(speed) / (2 * .pi))), seed: seed,
            hem: SIMD2(hem.lowerBound, max(hem.lowerBound + 0.0001, hem.upperBound)), spacing: max(spacing, 0), noise: max(noise, 0), ripple: max(ripple, 0), ripple_rate: max(rippleRate, 0),
            drift: drift, flow: max(flow, 0), attenuation: max(attenuation, 0), rays: max(rays, 0), ray_depth: rayDepth.unit,
            curtains: UInt32(min(max(curtains, 1), Int(effect_background_most_curtains))), mixing: mixing, octaves: octaves.layout)
        return EffectDraw(BackgroundFunction.curtains, record, colors: [sky, lower, upper].map(frame.context.resolveRGBA))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SurfaceEffect where Self == Aurora { public static var aurora: Self { Self() } }
