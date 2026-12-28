public import CoreGraphics
internal import EffectsLayout
internal import Encoding
internal import Foundation
internal import Interface
internal import MemberwiseInit
@unsafe @preconcurrency internal import Metal
public import Rendering
internal import ShadingLayout
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable @MemberwiseInit(.public) public struct LayerBody: RenderedEffect {
    @unsafe internal struct Lowered {
        let record: effect_layer_body
        let edge: LayerEdge
        let styles: [effect_layer_style]
        let lines: [effect_layer_line]
        let lamps: [metal_light]
        let knots: [field_knot]
        let corners: [field_section_corner]
        let tile: Data
        let colors: [SIMD4<Float>]
        let reach: Float
        let spread: Float

        var laid: (record: effect_layer_body, rows: RecordRows) {
            let step = 16
            let rows = unsafe edge.rows(followedBy: RecordRows(styles) + RecordRows(lines) + RecordRows(lamps) + RecordRows(knots) + RecordRows(corners))
            let place = (rows.bytes.count + step - 1) / step
            var record = unsafe self.record
            unsafe record.tile = tile.isEmpty ? 0 : UInt32(place + 1)
            return unsafe (record, tile.isEmpty ? rows : rows + RecordRows(bytes: Data(count: place * step - rows.bytes.count) + tile))
        }
    }

    public var outline: LayerOutline = .bounds
    public var surface: LayerSurface? = LayerSurface()
    public var foil: LayerFoil? = nil
    public var flakes: LayerFlakes? = nil
    public var styles: [LayerStyle] = []
    public var heights: FieldPicture? = nil

    public var drivers: EffectDriver {
        let parts = [outline.drivers, surface?.drivers ?? [], foil?.drivers ?? [], flakes?.drivers ?? []] + styles.map(\.drivers)
        return parts.reduce([]) { held, drivers in held.union(drivers) }
    }
    public var authoredColors: [EffectColor] { styles.flatMap(\.authoredColors) + (surface?.colors ?? []) + [flakes?.color].compactMap(\.self) + LayerLighting().colors }
    public var degradesOnReduceTransparency: Bool { surface?.passes ?? false }

    public var withoutTransparency: Self {
        degradesOnReduceTransparency
            ? with { body in body.surface = surface.flatMap { surface in surface.front.beading.bare < 1 ? surface.solid(showing: outline.liesOverPart ? .beneath : .color) : nil } } : self
    }

    private var beside: (picture: FieldPicture?, refusal: RenderingError?) {
        let shown = [outline.drawing, heights].shared
        return (shown.picture, shown.refusal ?? surface?.material.refusal)
    }

    private var edges: (across: metal_wrap_mode_code, down: metal_wrap_mode_code) { (surface?.backing.across ?? .clamp, surface?.backing.down ?? .clamp) }

    @unsafe private func finish(over body: effect_layer_body, in frame: EffectFrame) -> effect_layer_finish? {
        unsafe foil == nil && flakes == nil
            ? nil
            : effect_layer_finish(
                body: body, flakes: flakes?.scatter.record(at: frame.context.time, stream: "flakes") ?? metal_scatter_parameters(), flake: flakes?.record(in: frame) ?? effect_layer_flake(),
                foil: foil?.record(in: frame) ?? effect_layer_foil(), reserved: (0, 0, 0))
    }

    public func draw(in frame: EffectFrame) -> EffectDraw {
        let lowered = unsafe lowered(in: frame)
        let (record, rows) = unsafe lowered.laid
        let pixel = Float(frame.context.pixelLength)
        let reach = unsafe CGSize.square(max(lowered.reach, pixel))
        let spread = unsafe lowered.spread(in: frame.bounds.size, over: pixel)
        let (picture, refusal) = beside
        let driven = flakes?.scatter.members(at: \effect_layer_finish.flakes) ?? []
        var draw =
            switch unsafe (finish(over: record, in: frame), surface) {
            case (let finish?, _):
                unsafe EffectDraw(
                    finish, members: driven, payload: rows, colors: lowered.colors, picture: picture, reach: reach, spread: spread, refusal: refusal ?? frame.refusal(of: finish, by: unsafe effect_layer_finish_fits))
            case (nil, nil): unsafe EffectDraw(effect_layer_styles(body: record), payload: rows, colors: lowered.colors, picture: picture, reach: reach, spread: spread, refusal: refusal)
            case (nil, .some): unsafe EffectDraw(record, payload: rows, colors: lowered.colors, picture: picture, reach: reach, spread: spread, refusal: refusal)
            }
        draw.edges = edges
        return draw
    }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        switch flakes?.scatter.members(at: \effect_layer_finish.flakes).first {
        case .some: try draw(in: frame).encode(textures, in: frame, into: &graph)
        case nil:
            let (picture, refusal) = beside
            switch refusal {
            case let refusal?: throw refusal
            case nil: try graph.encode(plan(from: textures.source, beside: graph.texture(of: picture, over: textures, in: frame), into: textures.destination, in: frame))
            }
        }
    }

    private func plan(from source: (any MTLTexture)?, beside picture: (any MTLTexture)?, into target: any MTLTexture, in frame: EffectFrame) -> Pass.Plan {
        let finish = unsafe finish(over: effect_layer_body(), in: frame).map { finish in unsafe RecordRows([finish]).bytes }
        let rows = unsafe SheetRows([RegionGroup(frame: frame.bounds, outline: outline, style: RegionStyle(surface: surface, styles: styles))], in: frame, stored: target.pixelFormat)
        let (margin, reads, edges) = (frame.margin, UInt32(frame.reads()), edges)
        return Pass.Plan(
            size: SIMD2(target.width, target.height), reading: [effect_layer_role.layer: source.map { source in .texture(source) }, .beside: picture.map { picture in .texture(picture) }],
            writing: [effect_layer_role.picture: .texture(target)], library: .bundle(EffectLibrary.bundle)
        ) { request, storage, bytes, refusal in
            unsafe rows.withLayers { layers in
                let planned = { (finish: UnsafePointer<effect_layer_finish>?) in
                    let drawing = unsafe effect_layer_drawing(
                        layer: layers[0], finish: finish, margin: margin, pixel: rows.pixel, encoding: rows.encoding, reads: reads, across: edges.across, down: edges.down)
                    return withUnsafePointer(to: drawing) { drawing in unsafe effect_layer_plan(drawing, request, storage, bytes, refusal) }
                }
                let held = unsafe finish?.withUnsafeBytes { bytes in unsafe bytes.loadUnaligned(as: effect_layer_finish.self) }
                return unsafe held.map { held in withUnsafePointer(to: held) { place in unsafe planned(place) } } ?? planned(nil)
            }
        }
    }

    @unsafe internal func lowered(in frame: EffectFrame) -> Lowered {
        let (size, context) = (frame.bounds.size, frame.context)
        let lighting = surface?.lighting ?? context.lighting ?? LayerLighting()
        let origin = surface?.lighting == nil && context.lighting != nil ? frame.bounds.origin : .zero
        let place = SIMD4(Float(origin.x), Float(origin.y), Float(size.width), Float(size.height))
        let lamps = Array(lighting.lamps.filter { lamp in lamp.intensity > 0 }.prefix(Int(effect_layer_most_lamps)).map { lamp in lamp.record(in: size, context: context) })
        let edge = outline.edge(in: frame)
        let laid = styles.lowered(in: context, lean: lamps.map { lamp in effect_layer_lamp_lean(lamp.held, place) }.max() ?? 0)
        let light = effect_layer_light(
            room: lighting.room.record(in: context), surroundings: SIMD2(min(max(lighting.room.surroundings, 0), 1), Float(max(frame.points(lighting.room.reach), 0))), origin: place.lowHalf,
            white: lighting.white, lamps: UInt32(lamps.count))
        let drawn = surface ?? LayerSurface(backing: LayerBacking(opacity: 0))
        let own = outline.liesOverPart ? edge.widest(in: frame) : frame
        let (backing, frosted) = drawn.backing.record(under: drawn.material.surface.ior, in: own)
        let material = drawn.material.drawn(in: context, frosted: frosted)
        let first = Self.bytes(of: edge.regions) + Self.bytes(of: laid.styles) + Self.bytes(of: laid.lines) + Self.bytes(of: lamps) + Self.bytes(of: laid.knots)
        let faces = drawn.front.ribs.corners + drawn.back.ribs.corners
        let record = unsafe effect_layer_body(
            material: material.surface, backing: backing, light: light, outline: drawn.profile.record(of: edge, in: frame, sized: own, corners: first + Self.bytes(of: faces)),
            front: drawn.front.record(in: own, corners: first), back: drawn.back.record(in: own, corners: first + Self.bytes(of: drawn.front.ribs.corners)), glints: drawn.material.glints,
            content: drawn.content, regions: UInt32(edge.regions.count), styles: UInt32(laid.styles.count), lines: UInt32(laid.lines.count), lean: drawn.tilt.slope(in: frame), tile: 0,
            rise: material.steepest)
        let through = unsafe surface == nil ? 0 : withUnsafePointer(to: record.held) { body in unsafe effect_layer_body_reach(body) }
        return unsafe Lowered(
            record: record, edge: edge, styles: laid.styles, lines: laid.lines, lamps: lamps, knots: laid.knots, corners: faces + drawn.profile.drawn, tile: material.tile, colors: laid.colors,
            reach: max(through, laid.reach), spread: laid.reach)
    }

    private static func bytes<Row>(of rows: [Row]) -> Int { rows.count * MemoryLayout<Row>.stride }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension LayerBody.Lowered {
    fileprivate func spread(in size: CGSize, over pixel: Float) -> CGSize {
        let stretch = unsafe record.held.outline.stretch
        let swollen = { (factor: Float, side: CGFloat) in CGFloat(max(factor - 1, 0)) * side / 2 }
        let drawn = CGFloat(max(spread, pixel))
        return CGSize(width: drawn + swollen(stretch.x, size.width), height: drawn + swollen(stretch.y, size.height))
    }
}

// --- [SCENES]

private struct LampHandles: ViewModifier {
    private struct Grab {
        let start: CGPoint
        let lamp: Int?
    }

    @Binding var lighting: LayerLighting
    let reach: CGFloat

    @State private var size = CGSize.zero
    @State private var grab: Grab?

    func body(content: Content) -> some View {
        content.onGeometryChange(for: CGSize.self, of: \.size) { next in size = next }.surfaceLighting(lighting).simultaneousGesture(
            DragGesture(minimumDistance: 0, coordinateSpace: .local).onChanged { value in
                let begun = Grab(start: value.startLocation, lamp: lighting.lamp(nearest: value.startLocation, within: reach, in: size))
                let held = grab.flatMap { grab in grab.start == value.startLocation ? grab : nil } ?? begun
                grab = held
                lighting = held.lamp.map { index in lighting.moving(index, to: value.location, in: size) } ?? lighting
            })
    }
}

private struct SurfaceLighting: ViewModifier {
    let lighting: LayerLighting
    let interaction: SurfaceInteraction

    @State private var space = UUID()
    @State private var size = CGSize.zero

    func body(content: Content) -> some View {
        content.onGeometryChange(for: CGSize.self, of: \.size) { next in size = next }.coordinateSpace(.named(space)).environment(
            \.sceneLighting, SceneLighting(lighting: lighting.placed(in: size, following: interaction), space: space))
    }
}

extension View {
    public func surfaceLighting(_ lighting: Binding<LayerLighting>, grabbedWithin reach: CGFloat = 32) -> some View { modifier(LampHandles(lighting: lighting, reach: reach)) }

    public func surfaceLighting(_ lighting: LayerLighting) -> some View { followingPointer { interaction in SurfaceLighting(lighting: lighting, interaction: interaction) } }
}
