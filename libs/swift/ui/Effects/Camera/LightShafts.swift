internal import CoreGraphics
internal import EffectsLayout
internal import ImagingLayout
internal import MemberwiseInit
public import Rendering
internal import ShadingLayout
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct LightShafts: DrawnEffect {
    public var position: LayerPosition = .fixed(.center)
    public var intensity: Float = 0.55
    public var tint: Color = .white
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
    public var authoredColors: Set<Color> { [tint] }

    public func draw(in frame: EffectFrame) -> EffectDraw {
        let size = frame.bounds.size
        let place = position.point(in: size, following: frame.context.interaction)
        let color = frame.context.resolveLinearSRGB(tint)
        let longest = reach.map(frame.points) ?? Double(hypot(size.width, size.height))
        let shafts = imaging_shafts(
            lamp: imaging_lamp(at: place, light: max(intensity, 0) * color.w * SIMD3(color.x, color.y, color.z), radius: max(lampRadius, 0)),
            reach: Float(max(longest, 0) / Double(max(1, min(size.width, size.height)))), density: min(max(density, 0), 1.5), falloff: max(falloff, 0), jitter: min(max(jitter, 0), 1),
            samples: UInt32(min(frame.reads(), Int(imaging_shafts_sample_limit))), shade: min(max(shade, 0), 1),
            seed: metal_seed_parameters(seed: Int32(bitPattern: seed), draw: 0, stream: Self.self))
        let span = CGFloat(shafts.density)
        let reach = CGSize(width: max(abs(place.x), abs(size.width - place.x)) * span, height: max(abs(place.y), abs(size.height - place.y)) * span)
        return EffectDraw(
            effect_shafts(shafts: shafts, threshold: max(threshold, 0), knee: max(knee, 0), from: 1), members: Varying(1, follows: from).members(at: \.from, reach: .element), reach: reach,
            dithers: true)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SurfaceEffect where Self == LightShafts { public static var lightShafts: Self { Self() } }
