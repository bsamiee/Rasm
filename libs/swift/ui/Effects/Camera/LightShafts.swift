internal import CoreGraphics
internal import EffectsLayout
internal import Encoding
internal import ImagingLayout
internal import MemberwiseInit
public import Rendering
internal import ShadingLayout
internal import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable @MemberwiseInit(.public) public struct LightShafts: DrawnEffect {
    public var position: LayerPosition = .fixed(.center)
    public var intensity: Float = 0.55
    public var tint: EffectColor = .white
    public var lampRadius: Float = 0
    public var density: Float = 1
    public var reach: EffectLength? = nil
    public var falloff: Float = 2
    public var shade: Float = 0
    public var threshold: Float = 0.6
    public var knee: Float = 0.1
    public var jitter: Float = 0
    public var seed: UInt32 = 0
    public var from: Following? = nil

    public var drivers: EffectDriver { position.drivers.union(Varying(1, follows: from).drivers) }
    public var authoredColors: [EffectColor] { [tint] }

    public func draw(in frame: EffectFrame) -> EffectDraw {
        let size = frame.bounds.size
        let place = position.point(in: size, following: frame.context.interaction)
        let color = tint.sRGB(in: frame.context)
        let longest = reach.map(frame.points) ?? Double(hypot(size.width, size.height))
        let shafts = imaging_shafts(
            lamp: imaging_lamp(at: place, light: .one, radius: lampRadius), light: .init(intensity * color.w * SIMD3(color.x, color.y, color.z)),
            reach: Float(longest / Double(max(1, min(size.width, size.height)))), density: density, falloff: falloff, jitter: jitter,
            samples: UInt32(min(frame.reads(), Int(imaging_shafts_sample_limit))), shade: shade, seed: metal_seed_parameters(seed: seed, stream: "light-rays"))
        let span = CGFloat(shafts.held.density)
        let reach = CGSize(width: max(abs(place.x), abs(size.width - place.x)) * span, height: max(abs(place.y), abs(size.height - place.y)) * span)
        return EffectDraw(
            effect_shafts(shafts: shafts, threshold: threshold, knee: knee, from: 1), members: Varying(1, follows: from).members(at: \.from, reach: .element), reach: reach, dithers: true)
    }
}
