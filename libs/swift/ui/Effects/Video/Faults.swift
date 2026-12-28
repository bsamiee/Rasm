public import Imaging
public import ImagingLayout
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
internal import ShadingLayout
public import SwiftUI
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct BlockGlitch: DrawnEffect {
    public var damage: Glitch = .shifted
    public var blocks: Scatter = Scatter(spacing: 0.035, size: 0.0175, density: Varying(0.18, follows: .clusters(), least: 0.2), evenness: 0.75, levels: 3, growth: 1)
    public var tearsPerSecond: Double = 12
    public var motion: (any MTLTexture)? = nil

    public static func == (left: Self, right: Self) -> Bool {
        identical(left.damage, right.damage) && left.blocks == right.blocks && left.tearsPerSecond == right.tearsPerSecond && left.motion === right.motion
    }

    public var drivers: EffectDriver { tearsPerSecond > 0 ? blocks.drivers.union(.clock) : blocks.drivers }
    public var withoutFlashes: Self { with { glitch in glitch.tearsPerSecond = 0 } }

    public func draw(in frame: EffectFrame) -> EffectDraw {
        let side = Float(max(frame.context.pixelLength, min(frame.bounds.width, frame.bounds.height)))
        var glitch = damage
        glitch.blocks = blocks.record(at: frame.context.time, stream: "glitch")
        glitch.blocks.spacing = max(glitch.blocks.spacing, Float(frame.context.pixelLength) / side)
        glitch.blocks.seed.draw = frame.context.period(tearsPerSecond)
        let held = glitch.held
        let slid = abs(held.tear) + abs(held.drift) + abs(held.ragged) + simd_length(held.split)
        let moved = side * (simd_abs(held.shift) * max(1, abs(held.follow.x), abs(held.follow.y), abs(held.follow.z)) + slid)
        return EffectDraw(
            glitch, members: blocks.members(at: \.blocks), picture: motion.map { motion in .texture(motion) }, reach: CGSize(width: CGFloat(moved.x), height: CGFloat(moved.y)),
            refusal: frame.refusal(of: glitch, by: unsafe imaging_glitch_fits))
    }
}

@MemberwiseInit(.public) public struct SavedPicture: ComputeEffect {
    public var saves: [imaging_jpeg_copy] = [.init(quality: 75)]

    public func refusals(in _: EffectFrame) -> [RenderingError.Refusal] { saves.flatMap(\.refusals) }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let (picture, encoding) = try textures.working(.srgb, in: frame, into: &graph)
        let saved = try saves.isEmpty ? picture : graph.effectTexture(like: picture, format: .rgba16Float, label: "Effects.Saved")
        try graph.encode(saves.isEmpty ? [] : [.plan(saves.map(\.held).plan(of: picture, into: saved))])
        try textures.present(saved, as: encoding, in: frame, into: &graph)
    }
}
