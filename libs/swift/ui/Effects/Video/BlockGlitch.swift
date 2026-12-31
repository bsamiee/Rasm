internal import Containers
internal import CoreGraphics
internal import Encoding
public import Imaging
public import ImagingLayout
internal import MemberwiseInit
public import Rendering
internal import ShadingLayout
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable @MemberwiseInit(.public) public struct BlockGlitch: DrawnEffect {
    public var damage: imaging_glitch_settings = .shifted
    public var blocks: Scatter = Scatter(spacing: 0.035, size: 0.0175, density: Varying(0.18, follows: .clusters(), least: 0.2), evenness: 0.75, levels: 3, growth: 1)
    public var tearsPerSecond: Double = 12
    public var motion: FieldPicture? = nil

    public var drivers: EffectDriver { blocks.drivers.union(motion?.drivers ?? []).union(tearsPerSecond > 0 ? .clock : []) }
    public var authoredColors: [EffectColor] { blocks.authoredColors + (motion?.authoredColors ?? []) }
    public var withoutFlashes: Self { with { glitch in glitch.tearsPerSecond = 0 } }

    public func draw(in frame: EffectFrame) -> EffectDraw {
        let pitch = frame.pixelSize.extent
        let side = max(1, (frame.bounds.size.extent / pitch).min())
        var glitch = damage
        glitch.blocks = blocks.record(at: frame.context.time, stream: "glitch")
        glitch.blocks.spacing = max(glitch.blocks.spacing, 1 / (min(glitch.held.aspect, 1) * side))
        glitch.blocks.seed.draw = frame.context.period(tearsPerSecond)
        let held = glitch.held
        let slid = abs(held.tear) + abs(held.drift) + abs(held.ragged) + simd_length(held.split)
        let moved = pitch * side * (simd_abs(held.shift) * max(1, abs(held.follow.x), abs(held.follow.y), abs(held.follow.z)) + slid)
        return EffectDraw(
            glitch, members: blocks.members(at: \.blocks), picture: motion?.holding(.data), reach: CGSize(width: CGFloat(moved.x), height: CGFloat(moved.y)),
            refusal: frame.refusal(of: glitch, by: unsafe imaging_glitch_fits))
    }
}
