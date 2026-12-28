internal import CoreGraphics
internal import EffectsLayout
internal import Encoding
internal import Foundation
internal import Imaging
internal import MemberwiseInit
@unsafe @preconcurrency internal import Metal
public import Rendering
internal import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable @MemberwiseInit(.public) public struct LayerBody: RenderedEffect {
    public var outline: LayerOutline = .bounds
    public var surface: LayerSurface? = LayerSurface()
    public var foil: LayerFoil? = nil
    public var flakes: LayerFlakes? = nil
    public var styles: [LayerStyle] = []
    public var heights: FieldPicture? = nil

    public var drivers: EffectDriver {
        let parts: [EffectDriver?] = [outline.drivers, surface?.drivers, foil?.drivers, flakes?.drivers]
        return EffectDriver(parts.compactMap(\.self)).union(EffectDriver(styles.map(\.drivers)))
    }
    public var authoredColors: [EffectColor] {
        let parts: [[EffectColor]] = [styles.flatMap(\.colors), surface?.colors ?? [], flakes.map { flakes in [flakes.color] } ?? [], LayerLighting().colors]
        return parts.flatMap(\.self)
    }
    public var degradesOnReduceTransparency: Bool { surface?.passes ?? false }

    public var withoutTransparency: Self {
        degradesOnReduceTransparency
            ? with { body in body.surface = surface.flatMap { surface in surface.front.beading.bare < 1 ? surface.solid(showing: outline.liesOverPart ? .beneath : .color) : nil } } : self
    }

    private var edges: (across: metal_wrap_mode_code, down: metal_wrap_mode_code) { (surface?.backing.across ?? .clamp, surface?.backing.down ?? .clamp) }

    internal var beside: (picture: FieldPicture?, refusal: RenderingError?) {
        let shown = [outline.drawing, heights].shared
        return (shown.picture?.holding(.data), shown.refusal ?? surface?.material.refusal)
    }

    @unsafe private func finish(over body: effect_layer_body, in frame: EffectFrame) -> effect_layer_finish? {
        unsafe foil == nil && flakes == nil
            ? nil
            : effect_layer_finish(
                body: body, flakes: flakes?.scatter.record(at: frame.context.time, stream: "flakes") ?? metal_scatter_parameters(), flake: flakes?.record(in: frame) ?? effect_layer_flake(),
                foil: foil?.record(in: frame) ?? effect_layer_foil(), reserved: (0, 0, 0))
    }

    public func draw(in frame: EffectFrame) -> EffectDraw {
        let arena = RecordArena()
        let lowered = unsafe lowered(in: frame, by: arena)
        let (body, rows, reach) = unsafe withExtendedLifetime(arena) { unsafe lowered.layer.laid(in: frame.bounds.size) }
        let (beside, pixel) = (beside, Float(frame.context.pixelLength))
        func drawn<Record: BitwiseCopyable>(_ record: Record, _ members: [FieldMember<Record>] = [], refusal: RenderingError? = nil) -> EffectDraw {
            EffectDraw(
                record, members: members, payload: RecordRows(bytes: rows), colors: lowered.colors, picture: beside.picture, reach: .square(max(reach.read, pixel)),
                spread: .square(max(reach.thrown, pixel)), refusal: beside.refusal ?? refusal, refusals: lowered.refusals)
        }
        var draw =
            switch unsafe (finish(over: body, in: frame), surface) {
            case (let finish?, _): unsafe drawn(finish, flakes?.scatter.members(at: \effect_layer_finish.flakes) ?? [], refusal: frame.refusal(of: finish, by: effect_layer_finish_fits))
            case (nil, nil): unsafe drawn(effect_layer_styles(body: body))
            case (nil, .some): unsafe drawn(body)
            }
        draw.edges = edges
        return draw
    }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        switch unsafe (beside.refusal, flakes?.scatter.members(at: \effect_layer_finish.flakes).first) {
        case (let refusal?, _): throw refusal
        case (nil, .some): try draw(in: frame).encode(textures, in: frame, into: &graph)
        case (nil, nil): try graph.encode(plan(from: textures.source, beside: graph.texture(of: beside.picture, over: textures, in: frame), into: textures.destination, in: frame))
        }
    }

    private func plan(from source: (any MTLTexture)?, beside picture: (any MTLTexture)?, into target: any MTLTexture, in frame: EffectFrame) -> Pass.Plan {
        nonisolated(unsafe) let arena = RecordArena()
        let encoding = frame.context.destination.stored(in: target.pixelFormat).displayEncoding
        let finish = unsafe finish(over: effect_layer_body(), in: frame).map { finish in unsafe [finish.held] } ?? []
        nonisolated(unsafe) let drawing = unsafe effect_layer_drawing(
            layer: lowered(in: frame, storing: target.pixelFormat, by: arena).layer, finish: arena.list(finish), margin: frame.margin, pixel: Float(frame.context.pixelLength), encoding: encoding,
            reads: UInt32(frame.reads()), across: edges.across, down: edges.down)
        return Pass.Plan(
            size: SIMD2(target.width, target.height), reading: [effect_layer_role.layer: source.map { source in .texture(source) }, .beside: picture.map { picture in .texture(picture) }],
            writing: [effect_layer_role.picture: .texture(target)], library: .bundle(EffectLibrary.bundle)
        ) { request, storage, bytes, refusal in
            withExtendedLifetime(arena) { unsafe withUnsafePointer(to: drawing) { drawing in unsafe effect_layer_plan(drawing, request, storage, bytes, refusal) } }
        }
    }
}

private struct LayerRows: Ranged, RecordGroup {
    var edge: LayerEdge
    var styled: StyleRows
    var lamps: [metal_light]
    var front: [field_section_corner]
    var back: [field_section_corner]
    var rim: [field_section_corner]

    mutating func hold(in holder: inout RecordHolder) {
        holder.hold(&edge.regions)
        holder.hold(&edge.sides)
        holder.hold(&styled.styles)
        holder.hold(&styled.lines)
        holder.hold(&styled.knots)
        holder.hold(&lamps)
        holder.hold(&front)
        holder.hold(&back)
        holder.hold(&rim)
    }

    @unsafe func layer(_ body: effect_layer_body, tile: Data, colors: [SIMD4<Float16>], by arena: RecordArena) -> effect_layer {
        func drawn(_ corners: [field_section_corner]) -> field_section_corner_rows { unsafe field_section_corner_rows(first: arena.list(corners), count: UInt32(corners.count), offset: 0) }
        var body = unsafe body
        unsafe (body.regions, body.styles, body.lines, body.light.lamps) = (UInt32(edge.regions.count), UInt32(styled.styles.count), UInt32(styled.lines.count), UInt32(lamps.count))
        unsafe (body.front.pressing.corners, body.back.pressing.corners, body.outline.corners) = (drawn(front), drawn(back), drawn(rim))
        return unsafe effect_layer(
            body: body, regions: arena.list(edge.regions), styles: arena.list(styled.styles), lines: arena.list(styled.lines), lamps: arena.list(lamps), knots: arena.list(styled.knots),
            sides: arena.list(edge.sides), colors: arena.list(colors), tile: tile.isEmpty ? nil : UnsafeRawPointer(arena.copy(tile)).assumingMemoryBound(to: metal_surface_tile.self),
            knot_count: UInt32(styled.knots.count), side_count: UInt32(edge.sides.count), color_count: UInt32(colors.count))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension LayerBody {
    @unsafe internal func lowered(
        in frame: EffectFrame, storing format: MTLPixelFormat = .rgba16Float, by arena: RecordArena
    ) -> (layer: effect_layer, colors: [SIMD4<Float>], refusals: [RenderingError.Refusal]) {
        let (context, drawn) = (frame.context, surface ?? LayerSurface(backing: LayerBacking(opacity: 0)))
        let shared = surface?.lighting == nil ? context.lighting : nil
        let lit = (surface?.lighting ?? shared ?? LayerLighting()).records(in: frame, from: shared == nil ? .zero : frame.bounds.origin)
        let edge = outline.edge(in: frame)
        let body = unsafe drawn.body(around: edge, covering: outline.liesOverPart ? edge.widest(in: frame) : frame, in: frame, lit: lit.light)
        let rows = LayerRows(edge: edge, styled: styles.lowered(in: context), lamps: lit.lamps, front: drawn.front.ribs.corners, back: drawn.back.ribs.corners, rim: drawn.profile.drawn)
        let stored = rows.styled.colors.map { color in SIMD4<Float16>(EffectDraw.stored(color, in: context, for: format)) }
        return unsafe (rows.held.layer(body.held, tile: drawn.material.cells, colors: stored, by: arena), rows.styled.colors, body.refusals + rows.refusals)
    }
}

extension effect_layer {
    @unsafe internal func reach(in size: CGSize) -> effect_layer_reach {
        unsafe withUnsafePointer(to: self) { layer in unsafe effect_layer_reach_of(layer, Float(size.width), Float(size.height)) }
    }

    @unsafe fileprivate func laid(in size: CGSize) -> (body: effect_layer_body, rows: Data, reach: effect_layer_reach) {
        unsafe withUnsafePointer(to: self) { layer in
            var counted = unsafe effect_layer_body()
            var rows = unsafe Data(count: effect_layer_rows(layer, &counted, nil, 0))
            _ = unsafe rows.withUnsafeMutableBytes { rows in unsafe effect_layer_rows(layer, &counted, rows.baseAddress, rows.count) }
            return unsafe (counted, rows, reach(in: size))
        }
    }
}
