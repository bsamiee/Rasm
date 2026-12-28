public import CoreGraphics
public import EffectsLayout
internal import Imaging
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
internal import ShadingLayout
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct IndirectLight: RenderedEffect {
    public var light: effect_indirect_light = .glow
    public var reach: EffectLength = 32
    public var falloff: CGFloat = 0.08
    public var gain: Float = 0.65

    public static func == (left: Self, right: Self) -> Bool {
        left.reach == right.reach && left.falloff == right.falloff && left.gain == right.gain && identical(left.light, right.light)
    }

    private func light(in frame: EffectFrame, over pixel: CGFloat) -> effect_indirect_light {
        var sent = light
        (sent.reach, sent.falloff) = (Float(max(frame.points(reach), 0) / Double(pixel)), Float(max(0, falloff * pixel)))
        sent.tint = packed_float3(SIMD3(light.tint.x, light.tint.y, light.tint.z) * max(gain, 0))
        return sent
    }

    public func draw(in frame: EffectFrame) -> EffectDraw {
        var light = light(in: frame, over: 1)
        let (reads, levels) = (frame.reads(), light.levels == 0 ? 2 : Int(light.levels))
        let rays = max(1, min(1 << (2 * levels), reads / 4, Int(effect_indirect_light_ray_limit)))
        let steps = min(Float(reads / rays), Float(effect_indirect_light_step_limit), max(1, (light.reach / Float(max(light.spacing, 1))).rounded(.up)))
        (light.rays, light.steps) = (UInt32(rays), UInt32(steps))
        return EffectDraw(light, reach: .square(light.reach))
    }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let (source, destination, space) = (try textures.content(), textures.destination, frame.context.destination)
        try destination.requireExtent(of: [source])
        var light = light(in: frame, over: frame.context.pixelLength)
        light.reach = max(1, light.reach)
        (light.source, light.destination) = (space.stored(in: source.pixelFormat).displayEncoding, space.stored(in: destination.pixelFormat).displayEncoding)
        try graph.encode(light.plan(of: source, into: [.picture: destination]))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension effect_indirect_light {
    public func plan(of scene: any MTLTexture, reading pictures: [effect_indirect_light_role: any MTLTexture] = [:], into results: [effect_indirect_light_role: any MTLTexture]) -> Pass.Plan {
        Pass.Plan(
            effect_indirect_light_plan, self, reading: pictures.merging([.scene: scene]) { _, scene in scene }.mapValues { .texture($0) }, writing: results.mapValues { .texture($0) },
            library: .bundle(EffectLibrary.bundle))
    }
}

extension SurfaceEffect where Self == IndirectLight {
    public static var neonLight: Self { Self(light: .neon, reach: .share(1), falloff: 0.002, gain: 1) }
    public static var bouncedLight: Self { Self(light: .bounce, reach: 14, gain: 1) }
}
