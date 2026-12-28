public import CoreGraphics
internal import Darwin
internal import EffectsLayout
internal import ImagingLayout
internal import Interface
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
internal import ShadingLayout
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct ShapeComposer: DrawnEffect {
    public var cornerRadius: CGFloat = 0.045
    public var morphSmoothness: CGFloat = 0.027
    public var rimWidth: CGFloat = 0.003
    public var secondaryCenter: UnitPoint = UnitPoint(x: 0.72, y: 0.5)
    public var secondaryRadius: CGFloat = 0.09
    public var primaryColor: Color? = nil
    public var secondaryColor: Color? = nil
    public var panel: CGSize = CGSize(width: 0.7, height: 0.7)
    public var fillOpacity: CGFloat = 0
    public var copies: Scatter? = nil
    public var turn: Angle = .zero
    public var sizeSpread: CGFloat = 0
    public var edgeRoughness: CGFloat = 0
    public var edgeFrequency: Float = 2.5
    public var edgeOctaves: Double = 15
    public var edgeSeed: UInt32 = 0

    public var drivers: EffectDriver { copies?.drivers ?? .hover }
    public var authoredColors: Set<Color> { Set([primaryColor, secondaryColor].compactMap(\.self)) }

    public func draw(in frame: EffectFrame) -> EffectDraw {
        switch copies {
        case let copies?:
            let drawn = population(of: copies, in: frame.bounds.size, context: frame.context)
            return EffectDraw(
                ProceduralFunction.population, drawn.record, payload: drawn.outline.payload, colors: colors(in: frame.context), images: copies.pictures(in: frame.bounds.size),
                reach: copies.needsLight ? frame.bounds.size : .zero)
        case nil: return EffectDraw(ProceduralFunction.shape, merged(in: frame.bounds.size.extent / Float(frame.context.pixelLength), context: frame.context), colors: colors(in: frame.context))
        }
    }

    private func colors(in context: EffectContext) -> [SIMD4<Float>] {
        let ink = [context.resolveColor(primaryColor, fallback: \.accent), context.resolveColor(secondaryColor, fallback: \.selection)]
        return copies == nil ? ink : ink + [ink[0]]
    }

    private func style(frame: metal_packed_float3x2, band: Float) -> Shape_layer {
        let rim = Float(max(0, rimWidth))
        return Shape_layer(
            frame: frame, gate: .field(octaves: edgeOctaves), seed: metal_seed_parameters(seed: Int32(bitPattern: edgeSeed), draw: 0, stream: Shape_layer.self), band: band, outline_offset: -rim / 2,
            outline_width: rim, roughness: Float(max(0, edgeRoughness)), inverted: 0, roughness_frequency: max(0, edgeFrequency))
    }

    private func merged(in pixels: SIMD2<Float>, context: EffectContext) -> shader_shape {
        let center = context.interaction.location(resting: secondaryCenter)
        let side = max(1, pixels.min())
        let frame = GeneratedLayer.centered(in: pixels).frame
        return shader_shape(
            style: style(frame: frame, band: 1 / side), half_size: SIMD2(Float(panel.width.unit), Float(panel.height.unit)) * pixels / (2 * side), corner: Float(max(0, cornerRadius)),
            disc: (SIMD2(Float(center.x), Float(center.y)) - 0.5) * pixels / side, disc_radius: Float(max(0, secondaryRadius)), melting: Float(max(.ulpOfOne, morphSmoothness)),
            fill: Float(fillOpacity.unit))
    }

    private func population(of copies: Scatter, in size: CGSize, context: EffectContext) -> (record: shader_population_field, outline: metal_field_instruction_parameters) {
        var placed = copies
        placed.attitude.turn.x += Float(turn.radians)
        placed.variation.x += log2(1 + Float(sizeSpread.unit))
        let outline = metal_field_instruction_parameters.roundedBox(half: SIMD2(Float(panel.width.unit), Float(panel.height.unit)), corner: Float(max(0, cornerRadius)))
        let pixels = size.extent / Float(context.pixelLength)
        let record = shader_population_field(
            elements: placed.record(at: context.time, stream: ShapeComposer.self), clusters: .init(), cluster: .init(),
            sprite: population_sprite(
                program: metal_field_program_parameters(count: 1, depth: 1), style: style(frame: .identity, band: 1 / max(1, pixels.min())), radius: hypot(outline.reach.x, outline.reach.y),
                softness: 0, additivity: 0, colors: 2))
        return (record, outline)
    }

    public func encode(_ textures: EffectTextures, image: (any MTLTexture)?, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let source = try textures.content()
        switch copies {
        case let copies?:
            let drawn = population(of: copies, in: frame.bounds.size, context: frame.context)
            try GeneratedLayer.encode(
                Self.self, population: drawn.record, outline: drawn.outline.payload, colors: colors(in: frame.context), pictures: image, over: source, into: textures.destination,
                context: frame.context, session: textures.session, graph: &graph)
        case nil where isEnabled(context: frame.context, budget: frame.budget):
            try textures.destination.requireExtent(of: [source])
            let space = frame.context.destination
            let staged = StorageIdentity.overlaps(source, textures.destination) || space.stored(in: source.pixelFormat) != space.stored(in: textures.destination.pixelFormat)
            let target = try staged ? graph.effectTexture(like: source, label: "Shape.Destination") : textures.destination
            try draw(in: frame).encode(source: source, destination: target, context: frame.context, into: &graph)
            try graph.transferEffect(target, into: textures.destination, context: frame.context)
        case nil: try graph.transferEffect(source, into: textures.destination, context: frame.context)
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SurfaceEffect where Self == ShapeComposer { public static var shapeComposer: Self { Self() } }
