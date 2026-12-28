public import CoreGraphics
internal import EffectsLayout
internal import Imaging
internal import ImagingLayout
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

    @MemberwiseInit(.public) public struct RadianceCascades: RenderedEffect {
        public var reach: CGFloat = 32
        public var intensity: CGFloat = 0.65
        public var emissionThreshold: CGFloat = 0.55
        public var knee: CGFloat = 0.25
        public var falloff: CGFloat = 0.08
        public var probeSpacing: Int = 4
        public var levels: Int = 2

        public func draw(in frame: EffectFrame) -> EffectDraw {
            let extent = max(Float(reach), 0)
            let reads = frame.reads()
            let rays = min(1 << (2 * min(max(1, levels), 6)), reads / 4, Int(effect_indirect_light_ray_limit))
            let steps = min(Float(reads / rays), max(1, (extent / Float(max(1, probeSpacing))).rounded(.up)))
            let gain = Float(max(0, intensity))
            var record = effect_indirect_light_glow
            record.threshold = Float(max(emissionThreshold, 0))
            record.knee = Float(max(0, knee))
            record.reach = extent
            record.falloff = Float(max(0, falloff))
            record.tint = packed_float3(x: gain, y: gain, z: gain)
            record.rays = UInt32(rays)
            record.steps = UInt32(min(steps, Float(effect_indirect_light_step_limit)))
            return EffectDraw(LightFunction.gathered, record, reach: .square(extent))
        }

        public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
            let source = try textures.content()
            try LightingEffect.illuminate(
                source: source, destination: textures.destination, reach: reach, gain: intensity, threshold: emissionThreshold, knee: knee, occlusion: 0, falloff: falloff, spacing: probeSpacing,
                levels: levels, context: frame.context, budget: frame.budget, session: textures.session, into: &graph)
        }
    }

    @MemberwiseInit(.public) public struct IndirectLighting: RenderedEffect {
        public var radius: CGFloat = 14
        public var aoStrength: CGFloat = 0.45
        public var bounceStrength: CGFloat = 0.35
        public var falloff: CGFloat = 0.08
        public var probeSpacing: Int = 4
        public var levels: Int = 2

        public func draw(in frame: EffectFrame) -> EffectDraw {
            let extent = max(Float(radius), 0)
            let gain = Float(max(0, bounceStrength))
            var record = effect_indirect_light_bounce
            record.reach = extent
            record.falloff = Float(max(0, falloff))
            record.tint = packed_float3(x: gain, y: gain, z: gain)
            record.occlusion = Float(min(max(aoStrength, 0), 1))
            record.rays = min(record.rays, UInt32(frame.reads() / 4))
            return EffectDraw(LightFunction.gathered, record, reach: .square(extent))
        }

        public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
            let source = try textures.content()
            try LightingEffect.illuminate(
                source: source, destination: textures.destination, reach: radius, gain: bounceStrength, threshold: 0, knee: 0, occlusion: aoStrength, falloff: falloff, spacing: probeSpacing,
                levels: levels, context: frame.context, budget: frame.budget, session: textures.session, into: &graph)
        }
    }

    // --- [ENCODING]

    fileprivate static func join(_ context: EffectContext, source: (any MTLTexture)? = nil, destination: (any MTLTexture)? = nil, intensity: Float, core: Float = 0, occlusion: Float = 0) -> Glare_join
    {
        let encoding = { (texture: (any MTLTexture)?) in texture.map { context.destination.stored(in: $0.pixelFormat).displayEncoding } ?? context.destination.displayEncoding }
        return Glare_join(source: encoding(source), destination: encoding(destination), intensity: intensity, core: core, occlusion: occlusion)
    }

    fileprivate static func spread(
        source: any MTLTexture, above bright: Bright_pass_parameters, destination: any MTLTexture, intensity: Float, occlusion: Float, context: EffectContext, session: ComputeEffectSession,
        into graph: inout PassGraph, filtering: (any MTLTexture, any MTLTexture, inout PassGraph) throws(RenderingError) -> Void
    ) throws(RenderingError) {
        try destination.requireExtent(of: [source])
        let format = spreadFormat(source, destination)
        let selected = try extracted(source, above: bright, format: format, context: context, session: session, into: &graph)
        let glow = try session.resources(of: Glare_join.self, for: (source.width, source.height, format), in: graph) { allocator throws(RenderingError) in
            try allocator.texture(width: source.width, height: source.height, pixelFormat: format, label: "Light.Spread")
        }
        try filtering(selected, glow, &graph)
        let settings = join(context, source: source, destination: destination, intensity: intensity, occlusion: occlusion)
        try EffectLibrary.encode(ImageOptics.glareJoin(source, spread: glow, into: destination, settings: settings), into: &graph)
    }

    fileprivate static func spreadFormat(_ source: any MTLTexture, _ destination: any MTLTexture) -> MTLPixelFormat {
        source.device.supports32BitFloatFiltering && (source.pixelFormat == .rgba32Float || destination.pixelFormat == .rgba32Float) ? .rgba32Float : .rgba16Float
    }

    fileprivate static func extracted(
        _ source: any MTLTexture, above bright: Bright_pass_parameters, format: MTLPixelFormat, context: EffectContext, session: ComputeEffectSession, into graph: inout PassGraph
    ) throws(RenderingError) -> any MTLTexture {
        let selected = try session.resources(of: Glare_source.self, for: (source.width, source.height, format), in: graph) { allocator throws(RenderingError) in
            try allocator.texture(width: source.width, height: source.height, pixelFormat: format, label: "Light.Source")
        }
        let color = context.destination.stored(in: source.pixelFormat)
        let settings = Glare_source(bright: bright, opacity: 1, encoding: color.displayEncoding)
        try EffectLibrary.encode(ImageOptics.glareSource(source, into: selected, settings: settings), into: &graph)
        return selected
    }

    fileprivate static func illuminate(
        source: any MTLTexture, destination: any MTLTexture, reach: CGFloat, gain: CGFloat, threshold: CGFloat, knee: CGFloat, occlusion: CGFloat, falloff: CGFloat, spacing: Int, levels: Int,
        context: EffectContext, budget: EffectBudget, session: ComputeEffectSession, into graph: inout PassGraph
    ) throws(RenderingError) {
        let count = min(max(1, levels), 6)
        let range = Float(max(reach, context.pixelLength) / context.pixelLength)
        let interval = max(range, 1) * 3 / Float((1 << (count * 2)) - 1)
        let bright = Bright_pass_parameters(threshold: Float(max(threshold, 0)), knee: Float(min(max(knee, 0), max(threshold, 0))))
        try spread(
            source: source, above: bright, destination: destination, intensity: Float(max(gain, 0)), occlusion: Float(min(max(occlusion, 0), 1)), context: context, session: session, into: &graph
        ) { selected, output, graph throws(RenderingError) in
            try FieldImageEffect.radiance(baseInterval: interval, probeSpacing: max(1, spacing), maximumLevels: count, falloff: Float(max(falloff, 0) * context.pixelLength)).encode(
                EffectTextures(source: selected, destination: output, session: session), in: EffectFrame(covering: output, context: context, budget: budget), into: &graph)
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SurfaceEffect where Self == LightingEffect.AmbientWash { public static var ambientWash: Self { Self() } }
extension SurfaceEffect where Self == LightingEffect.RadianceCascades { public static var radianceCascades: Self { Self() } }
extension SurfaceEffect where Self == LightingEffect.IndirectLighting { public static var indirectLighting: Self { Self() } }
