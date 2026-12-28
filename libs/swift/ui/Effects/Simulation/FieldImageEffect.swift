public import CoreGraphics
internal import EffectsLayout
internal import Imaging
internal import ImagingLayout
internal import Interface
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public enum FieldImageEffect: ComputeEffect {
    case signedDistance(alphaThreshold: Float = 0.5)
    case radiance(baseInterval: Float = 4, probeSpacing: Int = 2, maximumLevels: Int = 6, falloff: Float = 0)

    public func encode(_ textures: EffectTextures, in _: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let source = try textures.content()
        switch self {
        case .signedDistance(let threshold) where threshold.isFinite: try distance(threshold: min(max(0, threshold), 1), mask: source, output: textures.destination, into: &graph)
        case .radiance(let interval, let spacing, let count, let falloff) where interval.isFinite && interval > 0 && spacing > 0 && count > 0 && falloff.isFinite && falloff >= 0:
            var light = effect_indirect_light()
            (light.opacity, light.reach, light.falloff, light.tint) = (1, .infinity, falloff, packed_float3(x: 1, y: 1, z: 1))
            (light.interval, light.spacing, light.levels) = (interval, UInt32(clamping: spacing), UInt32(min(count, Int(effect_indirect_light_level_limit))))
            try graph.encode(
                Pass.Plan(
                    effect_indirect_light_plan, light, reading: [effect_indirect_light_role.scene: .texture(source)], writing: [effect_indirect_light_role.light: .texture(textures.destination)],
                    library: .bundle(EffectLibrary.bundle)))
        case .signedDistance, .radiance: throw .unmet(.parameters)
        }
    }

    private func distance(threshold: Float, mask: any MTLTexture, output: any MTLTexture, into graph: inout PassGraph) throws(RenderingError) {
        try output.requireExtent(of: [mask])
        try output.requireFormat(in: [.r16Float, .r32Float, .rg16Float, .rg32Float, .rgba16Float, .rgba32Float])
        try graph.encode(Self.edge(of: mask, above: threshold).plan(of: mask, field: output))
    }

    fileprivate static func edge(of mask: any MTLTexture, above threshold: Float) -> imaging_distance_transform { .edge(of: mask.pixelFormat.hasAlpha ? 3 : 0, above: threshold) }
}

@MemberwiseInit(.public) public struct AlphaOutline: ComputeEffect, Equatable {
    public enum Position: Float, Sendable {
        case inside = -1
        case center = 0
        case outside = 1
    }

    private struct Drawn: DrawnEffect {
        let outline: AlphaOutline
        let distance: FieldPicture
        let range: Float

        var drivers: EffectDriver { outline.drivers }
        var authoredColors: Set<Color> { outline.authoredColors }

        func draw(in frame: EffectFrame) -> EffectDraw {
            let record = effect_alpha_outline(width: Float(outline.width.value), reach: Float(outline.maxDistance), alignment: outline.position.rawValue, range: range, margin: frame.margin)
            let reach = Float(range > 0 ? min(outline.maxDistance, CGFloat(range)) : outline.maxDistance) + Float(frame.context.pixelLength)
            return EffectDraw(
                record, members: outline.width.members(at: \.width, reach: .element), colors: [frame.context.resolveColor(outline.color, fallback: \.accent)], picture: distance, reach: .square(reach))
        }
    }

    public var width: Varying = 2
    public var maxDistance: CGFloat = 8
    public var position: Position = .outside
    public var alphaThreshold: Float = 0.5
    public var color: Color? = nil

    public var drivers: EffectDriver { width.drivers }
    public var authoredColors: Set<Color> { .stated(color) }
    public var appliesLimit: Bool { true }

    public func frame(distance: Image, range: CGFloat) -> some DrawnEffect { Drawn(outline: self, distance: .image(distance), range: Float(range)) }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let source = try textures.content()
        let field = try graph.effectTexture(like: source, format: .rgba16Float, label: "Effects.AlphaOutline")
        var edge = FieldImageEffect.edge(of: source, above: alphaThreshold)
        edge.texel_size = .init(x: Float(frame.context.pixelLength), y: Float(frame.context.pixelLength))
        try graph.encode(edge.plan(of: source, field: field))
        try Drawn(outline: self, distance: .texture(field), range: 0).encode(textures, in: frame, into: &graph)
    }
}
