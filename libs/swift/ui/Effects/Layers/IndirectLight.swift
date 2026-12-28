public import CoreGraphics
public import EffectsLayout
internal import Encoding
internal import Imaging
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
internal import ParametersLayout
public import Rendering

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable @MemberwiseInit(.public) public struct IndirectLight: RenderedEffect {
    public var light: effect_indirect_light = .glow
    public var reach: EffectLength = 32
    public var falloff: CGFloat = 0.08
    public var gain: Float = 0.65

    private func light(in frame: EffectFrame, over pixel: CGFloat) -> effect_indirect_light {
        var sent = light
        (sent.reach, sent.falloff) = (Float(frame.points(reach) / Double(pixel)), Float(falloff * pixel))
        sent.tint = packed_float3(SIMD3(light.tint.x, light.tint.y, light.tint.z) * max(gain, 0))
        return sent
    }

    public func draw(in frame: EffectFrame) -> EffectDraw {
        var light = light(in: frame, over: 1)
        let held = light.held
        let (reads, levels) = (frame.reads(), held.levels == 0 ? 2 : Int(held.levels))
        let directions: Int = min(1 << (2 * levels), reads / 4)
        let rays: Float = effect_indirect_light.held(Float(directions), at: \.rays)
        let affordable: Float = (Float(reads) / rays).rounded(.down)
        let steps: Float = effect_indirect_light.held(min(affordable, (held.reach / Float(held.spacing)).rounded(.up)), at: \.steps)
        (light.rays, light.steps) = (UInt32(rays), UInt32(steps))
        return EffectDraw(light, reach: .square(held.reach))
    }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let (source, destination, space) = (try textures.content(), textures.destination, frame.context.destination)
        try destination.requireExtent(of: [source])
        var light = light(in: frame, over: frame.context.pixelLength)
        (light.source, light.destination) = (space.stored(in: source.pixelFormat).displayEncoding, space.stored(in: destination.pixelFormat).displayEncoding)
        try graph.encode(light.held.plan(of: source, into: [.picture: destination]))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension effect_indirect_light {
    public func plan(of scene: any MTLTexture, reading pictures: [effect_indirect_light_role: any MTLTexture] = [:], into results: [effect_indirect_light_role: any MTLTexture]) -> Pass.Plan {
        unsafe Pass.Plan(
            effect_indirect_light_plan, self, reading: pictures.merging([.scene: scene]) { _, scene in scene }.mapValues { .texture($0) }, writing: results.mapValues { .texture($0) },
            library: .bundle(EffectLibrary.bundle))
    }
}

extension SurfaceEffect where Self == IndirectLight {
    public static var neonLight: Self { Self(light: .neon, reach: .share(1), falloff: 0.002, gain: 1) }
    public static var bouncedLight: Self { Self(light: .bounce, reach: 14, gain: 1) }
}
