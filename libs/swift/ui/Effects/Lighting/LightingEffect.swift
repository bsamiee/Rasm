public import CoreGraphics
internal import EffectsLayout
internal import Imaging
internal import Interface
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
internal import ShadingLayout
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

internal enum LightFunction: String, EffectFunction {
    case gathered = "indirect_light"

    var usage: Shader.UsageType { .layerEffect }
}

internal protocol PictureLight: RenderedEffect { func light(over pixel: CGFloat) -> effect_indirect_light }

public enum LightingEffect: Sendable {
    // --- [EFFECTS]

    @MemberwiseInit(.public) public struct AmbientWash: RenderedEffect {
        public var primaryColor: Color? = nil
        public var secondaryColor: Color? = nil
        public var speed: CGFloat = 0.5
        public var intensity: CGFloat = 0.25
        public var first: UnitPoint = .topLeading
        public var second: UnitPoint = .bottomTrailing
        public var drift: CGFloat = 0.18
        public var falloff: CGFloat = 2

        public var drivers: EffectDriver { speed * drift != 0 ? .clock : [] }
        public var authoredColors: Set<Color> { .stated(primaryColor, secondaryColor) }

        private func field(in context: EffectContext) -> PointGradient {
            let phase = context.time * Double(speed)
            let offset = SIMD2(Float(sin(phase)), Float(cos(phase * 0.7))) * Float(drift)
            let color = { (stated: Color?, fallback: KeyPath<ThemeUniforms, SIMD4<Float>>) in EffectContext.color(inLinearDisplayP3: context.resolveColor(stated, fallback: fallback)) }
            return PointGradient(
                points: [
                    .init(position: SIMD2(Float(first.x), Float(first.y)) + offset, color: color(primaryColor, \.accent)),
                    .init(position: SIMD2(Float(second.x), Float(second.y)) - offset, color: color(secondaryColor, \.surface))
                ], falloff: Float(max(0, falloff)), grain: 0)
        }

        private var limit: EffectLimit { EffectLimit(mix: Double(min(max(intensity, 0), 1)), space: .sceneLinear()) }

        public func draw(in frame: EffectFrame) -> EffectDraw { field(in: frame.context).draw(in: frame).limited(by: limit) }

        public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
            try Limited(base: field(in: frame.context), limit: limit).encode(textures, in: frame, into: &graph)
        }
    }

    @MemberwiseInit(.public) public struct RadianceCascades: PictureLight {
        public var reach: CGFloat = 32
        public var intensity: CGFloat = 0.65
        public var emissionThreshold: CGFloat = 0.55
        public var knee: CGFloat = 0.25
        public var falloff: CGFloat = 0.08
        public var probeSpacing: Int = 4
        public var levels: Int = 2

        internal func light(over pixel: CGFloat) -> effect_indirect_light {
            var light = effect_indirect_light_glow
            (light.threshold, light.knee) = (Float(max(emissionThreshold, 0)), Float(max(0, knee)))
            return light.sent(over: reach / pixel, losing: falloff * pixel, gain: intensity, spacing: probeSpacing, levels: levels)
        }
    }

    @MemberwiseInit(.public) public struct IndirectLighting: PictureLight {
        public var radius: CGFloat = 14
        public var aoStrength: CGFloat = 0.45
        public var bounceStrength: CGFloat = 0.35
        public var falloff: CGFloat = 0.08
        public var probeSpacing: Int = 4
        public var levels: Int = 2

        internal func light(over pixel: CGFloat) -> effect_indirect_light {
            var light = effect_indirect_light_bounce
            light.occlusion = Float(min(max(aoStrength, 0), 1))
            return light.sent(over: radius / pixel, losing: falloff * pixel, gain: bounceStrength, spacing: probeSpacing, levels: levels)
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension PictureLight {
    public func draw(in frame: EffectFrame) -> EffectDraw {
        var light = light(over: 1)
        let reads = frame.reads()
        let rays = min(1 << (2 * Int(light.levels)), reads / 4, Int(effect_indirect_light_ray_limit))
        let steps = min(Float(reads / rays), Float(effect_indirect_light_step_limit), max(1, (light.reach / Float(light.spacing)).rounded(.up)))
        (light.rays, light.steps) = (UInt32(rays), UInt32(steps))
        return EffectDraw(LightFunction.gathered, light, reach: .square(light.reach))
    }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let (source, destination, space) = (try textures.content(), textures.destination, frame.context.destination)
        try destination.requireExtent(of: [source])
        var light = light(over: frame.context.pixelLength)
        light.reach = max(1, light.reach)
        (light.source, light.destination) = (space.stored(in: source.pixelFormat).displayEncoding, space.stored(in: destination.pixelFormat).displayEncoding)
        try graph.encode(
            Pass.Plan(
                effect_indirect_light_plan, light, reading: [effect_indirect_light_role.scene: .texture(source)], writing: [effect_indirect_light_role.picture: .texture(destination)],
                library: .bundle(EffectLibrary.bundle)))
    }
}

extension effect_indirect_light {
    fileprivate func sent(over reach: CGFloat, losing falloff: CGFloat, gain: CGFloat, spacing: Int, levels: Int) -> Self {
        var light = self
        (light.reach, light.falloff, light.tint) = (Float(max(0, reach)), Float(max(0, falloff)), packed_float3(.init(repeating: Float(max(0, gain)))))
        (light.spacing, light.levels) = (UInt32(clamping: max(1, spacing)), UInt32(min(max(1, levels), Int(effect_indirect_light_level_limit))))
        return light
    }
}

extension SurfaceEffect where Self == LightingEffect.AmbientWash { public static var ambientWash: Self { Self() } }
extension SurfaceEffect where Self == LightingEffect.RadianceCascades { public static var radianceCascades: Self { Self() } }
extension SurfaceEffect where Self == LightingEffect.IndirectLighting { public static var indirectLighting: Self { Self() } }
