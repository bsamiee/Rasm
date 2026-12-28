public import EffectsLayout
internal import MemberwiseInit
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct LayeredRidges: BackgroundEffect {
    public var layers: Int = 7
    public var roughness: Float = 0.52
    public var haze: Float = 1.368
    public var frequency: Float = 1.65
    public var sunHeight: Float = 0.55
    public var drift: Float = 0.025
    public var sky: Color = .blue.opacity(0.8)
    public var terrain: Color = .indigo
    public var seed: UInt32 = 0
    public var horizon: Float = 0.83
    public var skyRise: Float = 0.39
    public var relief: Float = 0.22
    public var parallax: Float = 2.7
    public var shade: Float = 0.48
    public var crestWidth: Float = 0.012
    public var crestGain: Float = 0.22
    public var mixing: effect_background_mixing = .oklch

    public var drivers: EffectDriver { drift != 0 ? .clock : [] }
    public var authoredColors: Set<Color> { [sky, terrain] }

    public func draw(in frame: EffectFrame) -> EffectDraw {
        let record = effect_background_ridges(
            roughness: roughness.unit, haze: max(haze, 0), frequency: frequency.positive, sun: max(sunHeight, 0), travel: Float(frame.context.time * Double(drift)),
            layers: UInt32(min(max(layers, 1), Int(effect_background_most_ridges))), seed: seed, horizon: horizon, rise: skyRise, relief: max(relief, 0), parallax: max(parallax, 0),
            shade: shade.unit, crest_width: max(crestWidth, 0), crest_gain: max(crestGain, 0), mixing: mixing)
        return EffectDraw(BackgroundFunction.ridges, record, colors: [sky, terrain].map(frame.context.resolveRGBA))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SurfaceEffect where Self == LayeredRidges { public static var layeredRidges: Self { Self() } }
