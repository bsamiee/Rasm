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
        let plated = (foil?.foil.strength ?? 0) > 0
        let covered = plated || (flakes?.flake.strength ?? 0) > 0 || (surface?.backing.opacity ?? 0) > 0
        let shading = styles.contains { style in style.isVisible && style.line == nil && (style.style.height > 0 || style.style.copies == .swept) }
        let lamps = shading ? surface?.lighting?.drivers ?? [] : []
        let faces: EffectDriver = covered ? [heights?.drivers ?? [], surface?.drivers ?? []] : lamps
        let effect = covered || styles.contains(where: \.isVisible) ? outlineDrivers : []
        return [effect, faces, plated ? foil?.drivers ?? [] : [], flakes?.drivers ?? [], EffectDriver(styles.lazy.map(\.drivers))]
    }

    var outlineDrivers: EffectDriver { outline.drivers.union(surface?.profile.center.drivers ?? []) }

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
        return (shown.picture?.holding(.data), shown.refusal)
    }

    var edges: (across: shading_texture_wrap, down: shading_texture_wrap) { (surface?.backing.across ?? .clamp, surface?.backing.down ?? .clamp) }

    public func draw(in frame: EffectFrame) -> EffectDraw {
        let prepared = lowered(in: frame)
        let (body, rows, reach) = unsafe RecordArena.with { arena in unsafe prepared.layer(arena).laid(in: frame.bounds.size) }
        let (beside, pixel) = (beside, frame.pixelSize)
        func drawn<Record: BitwiseCopyable>(_ record: Record, _ members: [FieldMember<Record>] = [], refusal: RenderingError? = nil) -> EffectDraw {
            let failures = [beside.refusal].compactMap(\.self) + prepared.failures.map(RenderingError.refused) + [refusal].compactMap(\.self)
            return EffectDraw(
                record, members: members, payload: RecordRows(bytes: rows), palette: prepared.colors, picture: beside.picture, reach: pixel.covering(.square(reach.read)),
                spread: pixel.covering(.square(reach.thrown)), refusal: failures.first, refusals: failures.dropFirst().compactMap(\.refusal) + prepared.limits)
        }
        let draw =
            switch unsafe (finish(over: body, in: frame), surface) {
            case (let finish?, _): unsafe drawn(finish, flakes?.scatter.members(at: \effect_layer_finish.flakes) ?? [], refusal: frame.refusal(of: finish, by: effect_layer_finish_fits))
            case (nil, nil): unsafe drawn(effect_layer_styles(body: body))
            case (nil, .some): unsafe drawn(body)
            }
        let readsSurface = unsafe body.backing.opacity > 0 && (effect_layer_passes(body.material, body.content) || body.light.surroundings.x > 0)
        let readsAlpha =
            unsafe body.outline.source == .alpha
            && prepared.styles.contains { style in style.color.w > 0 && style.measure == .blurred && style.line == 0 && (style.radius > 0 || style.height > 0 || style.spread != 0) }
        return draw.with { draw in
            draw.edges = edges
            draw.usesPyramid = reach.read > 0 && (readsSurface || readsAlpha)
        }
    }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let beside = beside
        try beside.refusal?.raise()
        switch unsafe flakes?.scatter.members(at: \effect_layer_finish.flakes).first {
        case .some: try draw(in: frame).encode(textures, in: frame, into: &graph)
        case nil: try graph.encode(try plan(from: textures.source, beside: graph.texture(of: beside.picture, over: textures, in: frame), into: textures.destination, in: frame))
        }
    }

    struct Rows: Sendable {
        let colors: [EffectContext.ResolvedColor]
        let failures: [RenderingError.Refusal]
        let limits: [RenderingError.Refusal]
        let header: AuthoredRecord
        let front: [field_section_corner]
        let back: [field_section_corner]
        let rim: [field_section_corner]
        let regions: [effect_layer_region]
        let styles: [effect_layer_style]
        let lines: [effect_layer_line]
        let lamps: [shading_light]
        let knots: [field_knot]
        let sides: [effect_layer_side]
        let space: PixelColorSpace
        let tile: Data

        var failure: RenderingError.Refusal? { failures.first ?? limits.first { refusal in refusal.reason == .invalid } }

        @unsafe func layer(_ arena: RecordArena) -> effect_layer {
            @unsafe func drawing(_ corners: [field_section_corner]) -> field_section_corner_rows {
                unsafe field_section_corner_rows(first: arena.buffer(corners), count: UInt32(corners.count), offset: 0)
            }
            var body = unsafe header.stated(as: effect_layer_body.self)
            unsafe (body.front.pressing.corners, body.back.pressing.corners, body.outline.corners) = (drawing(front), drawing(back), drawing(rim))
            let peak = SIMD4(repeating: Float(Float16.greatestFiniteMagnitude))
            let palette = colors.lazy.map { color in SIMD4<Float16>(color.premultiplied(in: space).clamped(lowerBound: -peak, upperBound: peak)) }
            return unsafe effect_layer(
                body: body, regions: arena.buffer(regions), styles: arena.buffer(styles), lines: arena.buffer(lines), lamps: arena.buffer(lamps), knots: arena.buffer(knots),
                sides: arena.buffer(sides), colors: arena.buffer(palette), tile: tile.isEmpty ? nil : UnsafePointer(arena.copy(tile).bindMemory(to: shading_surface_tile.self, capacity: 1)),
                knot_count: UInt32(knots.count), side_count: UInt32(sides.count), color_count: UInt32(palette.count))
        }
    }

    func lowered(in frame: EffectFrame, storing format: MTLPixelFormat = .rgba16Float) -> Rows {
        let (context, drawn) = (frame.context, surface ?? LayerSurface(backing: LayerBacking(opacity: 0)))
        let shared = surface?.lighting == nil ? context.lighting : nil
        let lit = (surface?.lighting ?? shared ?? LayerLighting()).records(in: frame, over: shared == nil ? nil : context.stage, from: shared == nil ? .zero : frame.bounds.origin)
        let edge = outline.edge(in: frame)
        let (rows, tile) = (styles.lowered(in: context, regions: edge.regions.count), drawn.material.cells)
        var stated = unsafe drawn.body(around: edge, covering: outline.liesOverPart ? edge.widest(in: frame) : frame, in: frame, lit: lit.light)
        unsafe (stated.regions, stated.styles, stated.lines, stated.light.lamps) = (UInt32(edge.regions.count), UInt32(rows.styles.count), UInt32(rows.lines.count), UInt32(lit.lamps.count))
        let header = unsafe AuthoredRecord(stated)
        let failures = edge.failures + [lit.excess, tile.failure?.refusal?.within("surface.material")].compactMap(\.self) + rows.failures
        var limits = header.refusals + rows.limits
        func held<Record: BitwiseCopyable>(_ values: consuming [Record], under path: String? = nil) -> [Record] {
            let found = values.isEmpty ? [] : RecordLayout(of: Record.self).hold(&values)
            limits.append(contentsOf: found.lazy.map { refusal in path.map(refusal.within) ?? refusal })
            return values
        }
        let front = held(drawn.front.ribs.corners, under: "front.ribs")
        let back = held(drawn.back.ribs.corners, under: "back.ribs")
        let rim = held(drawn.profile.corners, under: "profile")
        let regions = held(edge.regions)
        let (lamps, knots, sides) = (held(lit.lamps), held(rows.knots), held(edge.sides))
        return Rows(
            colors: rows.colors, failures: failures, limits: limits, header: header, front: front, back: back, rim: rim, regions: regions, styles: rows.styles, lines: rows.lines, lamps: lamps,
            knots: knots, sides: sides, space: context.destination.stored(in: format), tile: tile.success ?? Data())
    }

    private func plan(from source: (any MTLTexture)?, beside picture: (any MTLTexture)?, into target: any MTLTexture, in frame: EffectFrame) throws(RenderingError) -> Pass.Plan {
        let prepared = lowered(in: frame, storing: target.pixelFormat)
        try RenderingError.require(none: prepared.failure)
        let finish = unsafe finish(over: effect_layer_body(), in: frame).map { finish in unsafe AuthoredRecord(finish) }
        try RenderingError.require(none: finish?.refusals.first { refusal in refusal.reason == .invalid })
        let (edges, reads, margin, size) = (edges, UInt32(clamping: frame.reads()), frame.margin, packed_float2((frame.canvas ?? frame.bounds).size))
        return unsafe Pass.Plan(
            effect_layer_plan, reading: .pictures([effect_layer_role.layer: source, .beside: picture]), writing: [effect_layer_role.picture: .texture(target)], library: EffectLibrary.planLibrary
        ) { arena in
            unsafe effect_layer_drawing(
                layer: prepared.layer(arena), finish: arena.stored(finish?.stated(as: effect_layer_finish.self)), margin: margin, size: size, encoding: prepared.space.displayEncoding, reads: reads,
                across: edges.across, down: edges.down)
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
