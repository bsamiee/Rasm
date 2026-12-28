internal import EffectsLayout
internal import MemberwiseInit
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct LightThreads: BackgroundEffect {
    public var count: Int = 24
    public var spread: Float = 0.44
    public var amplitude: Float = 0.12
    public var speed: Float = 0.35
    public var width: Float = 0.0018
    public var center: Float = 0.53
    public var intensity: Float = 0.66
    public var ground: Color = .black
    public var lower: Color = .teal
    public var upper: Color = .mint
    public var seed: UInt32 = 0
    public var sway: Float = 0.18
    public var core: Float = 0.72
    public var halo: Float = 0.17
    public var haloWidth: Float = 4
    public var ripple: Float = 7
    public var stagger: Float = 0.73
    public var first: SIMD2<Float> = SIMD2(2.6, 0.33)
    public var last: SIMD2<Float> = SIMD2(3.1, 0.29)

    public var drivers: EffectDriver { speed != 0 ? .clock : [] }
    public var authoredColors: Set<Color> { [ground, lower, upper] }

    public func draw(in frame: EffectFrame) -> EffectDraw {
        let record = effect_background_strands(
            spread: max(spread, 0), amplitude: amplitude, width: width.positive, center: center, intensity: max(intensity, 0), phase: Float(frame.context.cycle(Double(speed) / (2 * .pi))),
            strands: UInt32(min(max(count, 1), Int(effect_background_most_strands))), seed: seed, sway: sway, ripple: max(ripple, 0), stagger: stagger, core: max(core, 0), halo: max(halo, 0),
            halo_width: haloWidth.positive, first: pointwiseMax(first, .zero), last: pointwiseMax(last, .zero))
        return EffectDraw(BackgroundFunction.strands, record, colors: [ground, lower, upper].map(frame.context.resolveRGBA))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SurfaceEffect where Self == LightThreads { public static var lightThreads: Self { Self() } }
