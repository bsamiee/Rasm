public import Color
internal import Containers
public import CoreGraphics
public import EffectsLayout
internal import Encoding
internal import Imaging
internal import ImagingLayout
internal import Interface
internal import MemberwiseInit
@unsafe @preconcurrency internal import Metal
internal import ParametersLayout
public import Rendering
internal import ShadingLayout
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable @MemberwiseInit(.public) public struct NeonTube: DrawnEffect {
    @DefaultedCodable @MemberwiseInit(.public) public struct Glow: Equatable, Sendable {
        public var color: EffectColor
        public var strength: Float = 1
        public var radius: EffectLength
        public var ending: Float = 6
    }

    @DefaultedCodable @MemberwiseInit(.public) public struct Break: Equatable, Sendable {
        public var center: LayerPosition
        public var radius: EffectLength
    }

    public var outline: LayerOutline = .rounded()
    public var tube: effect_layer_tube = .neon
    public var gas: EffectColor = .stated(Color(.displayP3, red: 1, green: 0.25, blue: 0.55, opacity: 0.85))
    public var core: EffectColor = .stated(Color(.displayP3, red: 1, green: 0.95, blue: 0.9))
    public var glass: EffectColor = .stated(Color(white: 0.6, opacity: 0.35))
    public var gain: Float = 1.8
    public var bloom: Glow = Glow(color: .stated(Color(.displayP3, red: 0.95, green: 0.15, blue: 0.45)), strength: 0.6, radius: 8)
    public var wall: Glow? = nil
    public var wallDistance: EffectLength = 5.65
    public var wallAngle: Angle = .degrees(45)
    public var place: EffectLength = 0
    public var width: EffectLength = 5
    public var flickersPerSecond: Double = 24
    public var breaks: [Break] = []

    public var drivers: EffectDriver { EffectDriver(breaks.map(\.center.drivers)).union(outline.drivers).union(tube.flicker > 0 && flickersPerSecond != 0 ? .clock : []) }
    public var authoredColors: [EffectColor] { [gas, core, glass, bloom.color, wall?.color].compactMap(\.self) + outline.authoredColors }
    public var withoutFlashes: Self { with { steady in steady.tube.flicker = 0 } }

    public func draw(in frame: EffectFrame) -> EffectDraw {
        let (context, edge) = (frame.context, outline.edge(in: frame))
        let excess = RenderingError.Refusal.count(breaks.count, within: 0...Int(effect_layer_most_tube_breaks), at: "breaks").map(RenderingError.refused)
        let gaps = (excess == nil ? breaks : []).map { gap in
            let center = gap.center.point(in: frame.bounds.size, following: context.decorativeInteraction)
            return effect_layer_tube_break(center: SIMD2(Float(center.x), Float(center.y)), radius: Float(frame.points(gap.radius)))
        }
        let lit = { (color: EffectColor) in color.sRGB(in: context) * SIMD4(gain, gain, gain, 1) }
        let shed = { (glow: Glow) in (glow.color.sRGB(in: context).shone(by: max(glow.strength, 0)), SIMD2(Float(frame.points(glow.radius)), glow.ending)) }
        let drawn = tube.with { tube in
            (tube.gas, tube.core, tube.glass) = (lit(gas), lit(core), glass.sRGB(in: context))
            (tube.bloom, tube.bloom_reach) = shed(bloom)
            (tube.wall, tube.wall_reach) = wall.map(shed) ?? (packed_float3(), .zero)
            tube.wall_offset = Float(frame.points(wallDistance)) * wallAngle.direction
            (tube.place, tube.width) = (Float(frame.points(place)), Float(frame.points(width)))
            tube.flickers = Float((context.time * flickersPerSecond).truncatingRemainder(dividingBy: Double(UInt16.max) + 1))
            (tube.shape, tube.breaks) = (edge.shape, UInt32(gaps.count))
        }
        return EffectDraw(
            drawn, payload: edge.rows(followedBy: RecordRows(gaps)), picture: edge.picture, reach: .zero, spread: .square(max(effect_layer_tube_spread(drawn.held), 0)), refusal: edge.refusal ?? excess
        )
    }
}

@DefaultedCodable @MemberwiseInit(.public) public struct BledInk: DrawnEffect {
    public var outline: LayerOutline = .rounded()
    public var ink: effect_layer_bleed = .writing
    public var color: EffectColor = .stated(Color(.displayP3, red: 0.1, green: 0.1, blue: 0.14))
    public var fibers: Angle = .zero
    public var fiber: EffectLength = 4
    public var spread: EffectLength = 1.5
    public var stroke: EffectLength = 2

    public var drivers: EffectDriver { outline.drivers }
    public var authoredColors: [EffectColor] { [color] + outline.authoredColors }

    public func draw(in frame: EffectFrame) -> EffectDraw {
        let edge = outline.edge(in: frame)
        let drawn = ink.with { ink in
            (ink.color, ink.heading, ink.shape) = (color.sRGB(in: frame.context), fibers.direction, edge.shape)
            (ink.fiber, ink.spread, ink.stroke) = (Float(frame.points(fiber)), Float(frame.points(spread)), Float(frame.points(stroke)))
        }
        let spread = effect_layer_bleed_reach(drawn.held, Float(frame.pixelSpan))
        return EffectDraw(drawn, payload: edge.rows(), picture: edge.picture, reach: .zero, spread: .square(spread), refusal: edge.refusal)
    }
}

@DefaultedCodable @MemberwiseInit(.public) public struct AlphaOutline: ComputeEffect, Equatable {
    private struct Drawn: DrawnEffect, UnkeptEffect {
        let outline: AlphaOutline
        let distance: FieldPicture
        let range: Float

        var drivers: EffectDriver { outline.drivers }
        var authoredColors: [EffectColor] { outline.authoredColors }

        func draw(in frame: EffectFrame) -> EffectDraw {
            let record = outline.record(range: range, margin: frame.margin)
            let reach = SIMD2(repeating: range > 0 ? min(record.held.reach, range) : record.held.reach) + frame.pixelSize.extent
            return EffectDraw(record, members: outline.width.members(at: \.width, reach: .element), palette: [outline.color.resolved(in: frame.context)], picture: distance, reach: CGSize(reach))
        }
    }

    public var width: Varying = 2
    public var maxDistance: CGFloat = 8
    public var side: Float = 1
    public var alphaThreshold: Float = 0.5
    public var color: EffectColor = .theme(.accent)

    public var drivers: EffectDriver { width.drivers }
    public var authoredColors: [EffectColor] { [color] + width.authoredColors }
    public var appliesLimit: Bool { true }

    public func refusals(in _: EffectFrame) -> [RenderingError.Refusal] { record().refusals + (width.follows?.field.refusals ?? []) }
    public func frame(distance: FieldPicture, range: CGFloat) -> some DrawnEffect { Drawn(outline: self, distance: distance, range: Float(range)) }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let source = try textures.content()
        let field = try graph.effectTexture(like: source, format: .r16Float, label: "Effects.AlphaOutline")
        let level = min(max(alphaThreshold, .leastNormalMagnitude), 1)
        let points = imaging_relief_domain(texelSize: frame.pixelSize.extent)
        let shape = imaging_distance_transform.edge(of: FieldPicture.texture(source).covering.rawValue, above: level, over: points)
        try graph.encode(shape.plan(of: source, field: field))
        try Drawn(outline: self, distance: .texture(field), range: 0).encode(textures, in: frame, into: &graph)
    }

    private func record(range: Float = 0, margin: SIMD4<Float> = .zero) -> effect_alpha_outline {
        effect_alpha_outline(width: Float(width.value), reach: Float(maxDistance), alignment: side, range: range, margin: margin)
    }
}
