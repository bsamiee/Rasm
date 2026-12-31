internal import Containers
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
        let parts: [EffectDriver?] = [outline.drivers, heights?.drivers, surface?.drivers, foil?.drivers, flakes?.drivers]
        return EffectDriver(parts.compactMap(\.self)).union(EffectDriver(styles.map(\.drivers)))
    }

    public var authoredColors: [EffectColor] {
        let parts: [[EffectColor]] = [
            outline.authoredColors, heights?.authoredColors ?? [], styles.flatMap(\.colors), surface?.colors ?? [], flakes.map { flakes in [flakes.color] + flakes.scatter.authoredColors } ?? [],
            surface != nil && surface?.lighting == nil ? LayerLighting().colors : []
        ]
        return parts.flatMap(\.self)
    }

    public var degradesOnReduceTransparency: Bool { surface?.passes ?? false }

    public var withoutTransparency: Self {
        degradesOnReduceTransparency
            ? with { body in body.surface = surface.flatMap { surface in surface.front.beading.bare < 1 ? surface.solid(showing: outline.liesOverPart ? .beneath : .color) : nil } } : self
    }

    var beside: (picture: FieldPicture?, refusal: RenderingError?) {
        let shown = [outline.drawing, heights].shared
        return (shown.picture?.holding(.data), shown.refusal ?? surface?.material.cells.failure)
    }

    private var edges: (across: shading_texture_wrap, down: shading_texture_wrap) { (surface?.backing.across ?? .clamp, surface?.backing.down ?? .clamp) }

    public func draw(in frame: EffectFrame) -> EffectDraw {
        let arena = RecordArena()
        let (layer, colors, refusals) = unsafe lowered(in: frame, by: arena)
        let (body, rows, reach) = unsafe withExtendedLifetime(arena) { unsafe layer.laid(in: frame.bounds.size) }
        let (beside, pixel) = (beside, frame.pixelSize)
        func drawn<Record: BitwiseCopyable>(_ record: Record, _ members: [FieldMember<Record>] = [], refusal: RenderingError? = nil) -> EffectDraw {
            EffectDraw(
                record, members: members, payload: RecordRows(bytes: rows), palette: colors, picture: beside.picture, reach: pixel.covering(.square(reach.read)),
                spread: pixel.covering(.square(reach.thrown)), refusal: beside.refusal ?? refusal, refusals: refusals)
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
        case (nil, nil): try graph.encode(try plan(from: textures.source, beside: graph.texture(of: beside.picture, over: textures, in: frame), into: textures.destination, in: frame))
        }
    }

    @unsafe func lowered(
        in frame: EffectFrame, storing format: MTLPixelFormat = .rgba16Float, by arena: RecordArena
    ) -> (layer: effect_layer, colors: [EffectContext.ResolvedColor], refusals: [RenderingError.Refusal]) {
        let (context, drawn) = (frame.context, surface ?? LayerSurface(backing: LayerBacking(opacity: 0)))
        let shared = surface?.lighting == nil ? context.lighting : nil
        let lit = (surface?.lighting ?? shared ?? LayerLighting()).records(in: frame, over: shared == nil ? nil : context.stage, from: shared == nil ? .zero : frame.bounds.origin)
        let edge = outline.edge(in: frame)
        let (rows, tile) = (styles.lowered(in: context, regions: edge.regions.count), drawn.material.cells.success ?? Data())
        var stated = unsafe drawn.body(around: edge, covering: outline.liesOverPart ? edge.widest(in: frame) : frame, in: frame, lit: lit.light)
        unsafe (stated.regions, stated.styles, stated.lines, stated.light.lamps) = (UInt32(edge.regions.count), UInt32(rows.styles.count), UInt32(rows.lines.count), UInt32(lit.lamps.count))
        let excess = RenderingError.Refusal.count(lit.lamps.count, within: 0...Int(effect_layer_most_lamps), at: "lighting.lamps")
        let failures = [edge.refusal, excess.map(RenderingError.refused)].compactMap { error in
            error.map { error in RenderingError.Refusal(.invalid, at: error.refusal?.place, stating: error.refusal?.description ?? "\(error)") }
        }
        var refusals = unsafe stated.refusals + rows.refusals + failures
        @unsafe func list<Record: BitwiseCopyable>(_ stated: [Record]) -> UnsafeMutablePointer<Record>? {
            var held = stated
            refusals += RecordLayout(of: Record.self).hold(&held)
            return unsafe arena.list(held)
        }
        @unsafe func drawing(_ corners: [field_section_corner]) -> field_section_corner_rows { unsafe field_section_corner_rows(first: list(corners), count: UInt32(corners.count), offset: 0) }
        var body = unsafe stated.held
        unsafe (body.front.pressing.corners, body.back.pressing.corners, body.outline.corners) = (drawing(drawn.front.ribs.corners), drawing(drawn.back.ribs.corners), drawing(drawn.profile.corners))
        let space = context.destination.stored(in: format)
        let colors = rows.colors.map { color in SIMD4<Float16>(color.premultiplied(in: space)) }
        let layer = unsafe effect_layer(
            body: body, regions: list(edge.regions), styles: list(rows.styles), lines: list(rows.lines), lamps: list(lit.lamps), knots: list(rows.knots), sides: list(edge.sides),
            colors: arena.list(colors), tile: tile.isEmpty ? nil : UnsafePointer(arena.copy(tile).bindMemory(to: shading_surface_tile.self, capacity: 1)), knot_count: UInt32(rows.knots.count),
            side_count: UInt32(edge.sides.count), color_count: UInt32(colors.count))
        return unsafe (layer, rows.colors, refusals)
    }

    private func plan(from source: (any MTLTexture)?, beside picture: (any MTLTexture)?, into target: any MTLTexture, in frame: EffectFrame) throws(RenderingError) -> Pass.Plan {
        nonisolated(unsafe) let arena = RecordArena()
        let encoding = frame.context.destination.stored(in: target.pixelFormat).displayEncoding
        let finish = unsafe finish(over: effect_layer_body(), in: frame).map { finish in unsafe [finish.held] } ?? []
        let (layer, _, refusals) = unsafe lowered(in: frame, storing: target.pixelFormat, by: arena)
        try RenderingError.require(none: refusals.filter { refusal in refusal.reason == .invalid })
        nonisolated(unsafe) let drawing = unsafe effect_layer_drawing(
            layer: layer, finish: arena.list(finish), margin: frame.margin, size: packed_float2((frame.canvas ?? frame.bounds).size), encoding: encoding, reads: UInt32(frame.reads()),
            across: edges.across, down: edges.down)
        return unsafe Pass.Plan(
            effect_layer_plan, reading: .pictures([effect_layer_role.layer: source, .beside: picture]), writing: [effect_layer_role.picture: .texture(target)], library: EffectLibrary.planLibrary
        ) { storage in
            unsafe storage.keep(arena)
            return unsafe drawing
        }
    }

    @unsafe private func finish(over body: effect_layer_body, in frame: EffectFrame) -> effect_layer_finish? {
        unsafe foil == nil && flakes == nil
            ? nil
            : effect_layer_finish(
                body: body, flakes: flakes?.scatter.record(at: frame.context.time, stream: "flakes") ?? shading_scatter_settings(), flake: flakes?.record(in: frame) ?? effect_layer_flake(),
                foil: foil?.record(in: frame) ?? effect_layer_foil(), reserved: (0, 0, 0))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension effect_layer {
    @unsafe func reach(in size: CGSize) -> effect_layer_reach { withUnsafePointer(to: self) { layer in unsafe effect_layer_reach_of(layer, Float(size.width), Float(size.height)) } }

    @unsafe fileprivate func laid(in size: CGSize) -> (body: effect_layer_body, rows: Data, reach: effect_layer_reach) {
        withUnsafePointer(to: self) { layer in
            var counted = unsafe effect_layer_body()
            var rows = unsafe Data(count: effect_layer_rows(layer, &counted, nil, 0))
            var output = rows.mutableBytes
            _ = unsafe effect_layer_rows(layer, &counted, &output)
            return unsafe (counted, rows, reach(in: size))
        }
    }
}
