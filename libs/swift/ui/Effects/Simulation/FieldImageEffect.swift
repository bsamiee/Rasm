public import CoreGraphics
public import EffectsLayout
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
        try EffectLibrary.encode(Self.edge(of: mask, above: threshold).passes(from: mask, field: output), into: &graph)
    }

    fileprivate static func edge(of mask: any MTLTexture, above threshold: Float) -> imaging_distance_transform { .edge(of: mask.pixelFormat.defaultCoverageChannel.rawValue, above: threshold) }
}

@MemberwiseInit(.public) public struct AlphaOutline: ComputeEffect, Equatable {
    private struct Frame: DrawnEffect {
        let outline: AlphaOutline
        let distance: Image
        let range: Float

        var drivers: EffectDriver { outline.drivers }
        var authoredColors: Set<Color> { outline.authoredColors }

        func draw(in frame: EffectFrame) -> EffectDraw {
            let record = outline.record(at: frame.context.time, range: range)
            let reach = min(CGFloat(record.reach), CGFloat(range)) + frame.context.pixelLength
            return EffectDraw(
                ProceduralFunction.alphaOutline, record, colors: [frame.context.resolveColor(outline.color, fallback: \.accent)], images: [distance], reach: CGSize(width: reach, height: reach))
        }
    }

    public var width: Varying = 2
    public var maxDistance: CGFloat = 8
    public var position: shader_stroke_position = .outside
    public var alphaThreshold: Float = 0.5
    public var color: Color? = nil

    public var drivers: EffectDriver { width.follows?.drivers ?? [] }
    public var authoredColors: Set<Color> { Set([color].compactMap(\.self)) }

    public func frame(distance: Image, range: CGFloat) throws(RenderingError) -> some DrawnEffect {
        try validate()
        try RenderingError.require(Float(range).isFinite && Float(range) > 0, .parameters)
        try RenderingError.require(width.follows?.readsPicture != true, .parameters)
        return Frame(outline: self, distance: distance, range: Float(range))
    }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let source = try textures.content()
        try textures.destination.requireExtent(of: [source])
        try RenderingError.require((width.follows?.readsPicture == true) == (textures.picture != nil), .requiredInput)
        try validate()
        let input = frame.context.destination.stored(in: source.pixelFormat).displayEncoding
        let destinationSpace = frame.context.destination.stored(in: textures.destination.pixelFormat).linear
        let ink = EffectContext.convertLinearDisplayP3(frame.context.resolveColor(color, fallback: \.accent), to: destinationSpace)
        let premultiplied = SIMD4(ink.x * ink.w, ink.y * ink.w, ink.z * ink.w, ink.w)
        let outline = record(at: frame.context.time, range: 0)
        let placed = shader_effect_frame(frame.context, in: textures.destination.pixelFormat, size: MemoryLayout<shader_alpha_outline>.size)
        try RenderingError.require(placed.pixel > 0 && placed.pixel.isFinite, .parameters)
        let reach = min(outline.reach, 0.5 * (1 + abs(outline.alignment)) * outline.width.value)
        let active = reach > 0 && ink.w > 0
        let sites: (any MTLTexture)? =
            active
            ? try textures.session.resources(of: Self.self, for: (source.width, source.height), in: graph) { allocator throws(RenderingError) in
                try allocator.texture(width: source.width, height: source.height, pixelFormat: .rgba16Unorm, label: "Effects.AlphaOutline.Sites")
            } : nil
        let nearest = try sites.map { sites throws(RenderingError) in try FieldImageEffect.edge(of: source, above: alphaThreshold).passes(from: source, sites: sites) } ?? []
        let paint = EffectLibrary.pass(
            "alpha_outline_field", textures: [textures.destination, source, sites, textures.picture], buffers: [.value(placed), .value(outline), .value(premultiplied), .value(input)])
        try EffectLibrary.encode(nearest + [paint], into: &graph, label: "Alpha Outline")
    }

    private func validate() throws(RenderingError) {
        try RenderingError.require(
            Float(width.value).isFinite && width.value >= 0 && width.least.isFinite && Float(maxDistance).isFinite && maxDistance >= 0 && (0...1).contains(alphaThreshold), .parameters)
    }

    private func record(at time: Double, range: Float) -> shader_alpha_outline {
        let alignment: Float =
            switch position {
            case .inside: -1
            case .center: 0
            case .outside: 1
            }
        return shader_alpha_outline(width: width.record(at: time), reach: Float(maxDistance), alignment: alignment, range: range)
    }
}
