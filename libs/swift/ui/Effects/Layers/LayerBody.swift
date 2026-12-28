public import CoreGraphics
internal import EffectsLayout
internal import Foundation
internal import Interface
internal import MemberwiseInit
@unsafe @preconcurrency internal import Metal
public import Rendering
internal import ShadingLayout
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

internal enum LayerFunction: String, EffectFunction {
    case body = "effect_layer_body"
    case styles = "effect_layer_styles"
    case finish = "effect_layer_finish"
    case sweep = "effect_layer_sweep"
    case tube = "effect_layer_tube"
    case bleed = "effect_layer_bleed"

    var name: String { "\(rawValue)_view" }
    var textureName: String? { rawValue }
    var usage: Shader.UsageType {
        switch self {
        case .body, .styles, .finish: .layerEffect
        case .sweep, .tube, .bleed: .colorEffect
        }
    }
}

@MemberwiseInit(.public) public struct LayerBody: RenderedEffect {
    @unsafe internal struct Lowered {
        let record: effect_layer_body
        let regions: [effect_layer_region]
        let styles: [effect_layer_style]
        let lines: [effect_layer_line]
        let lamps: [metal_light]
        let knots: [field_knot]
        let corners: [field_section_corner]
        let colors: [SIMD4<Float>]
        let image: Image?
        let reach: Float
        let spread: Float

        var rows: Data {
            unsafe Data(elements: regions) + Data(elements: styles) + Data(elements: lines) + Data(elements: lamps) + Data(elements: knots) + Data(elements: corners)
        }
    }

    public var outline: LayerOutline = .bounds
    public var surface: LayerSurface? = LayerSurface()
    public var foil: LayerFoil? = nil
    public var flakes: LayerFlakes? = nil
    public var styles: [LayerStyle] = []
    public var heights: Image? = nil

    public var drivers: EffectDriver {
        let parts = [outline.drivers, surface?.drivers ?? [], foil?.drivers ?? [], flakes?.drivers ?? []] + styles.map(\.drivers)
        return parts.reduce([]) { held, drivers in held.union(drivers) }
    }
    public var authoredColors: Set<Color> {
        styles.reduce((surface?.colors ?? []).union(flakes?.color.authored ?? []).union(LayerLighting().colors)) { held, style in held.union(style.authoredColors) }
    }
    public var degradesOnReduceTransparency: Bool {
        let record = unsafe lowered(in: EffectFrame(size: .zero)).record
        return unsafe record.backing.opacity > 0 && withUnsafePointer(to: record) { body in unsafe effect_layer_body_passes(body) }
    }

    public var withoutTransparency: Self {
        let straight = LayerLamp(placement: .distant(toward: SIMD3(0, 0, 1), radius: .degrees(1)), intensity: .pi)
        return degradesOnReduceTransparency
            ? with { body in
                body.surface?.material = .opaque(.theme(\.surface), roughness: 1, index: 1)
                body.surface?.backing = LayerBacking(thickness: surface?.backing.thickness ?? 0)
                (body.surface?.front, body.surface?.back, body.surface?.content) = (.plain, .plain, outline.liesOverPart ? .beneath : .color)
                body.surface?.lighting = LayerLighting(lamps: [straight], room: LayerRoom(intensity: 0))
            } : self
    }

    public func draw(in frame: EffectFrame) -> EffectDraw {
        let lowered = unsafe lowered(in: frame)
        let record = unsafe lowered.record
        let pixel = Float(frame.context.pixelLength)
        let reach = unsafe CGSize.square(max(lowered.reach, pixel))
        let spread = unsafe lowered.spread(in: frame.bounds.size, over: pixel)
        let images = unsafe [lowered.image, heights]
        switch (foil, flakes) {
        case (nil, nil):
            return unsafe EffectDraw(surface == nil ? LayerFunction.styles : .body, record, payload: lowered.rows, colors: lowered.colors, images: images, reach: reach, spread: spread)
        case (let foil, let flakes):
            let finish = unsafe effect_layer_finish(
                body: record, flakes: flakes?.scatter.record(at: frame.context.time).elements ?? metal_scatter_parameters(), flake: flakes?.record(in: frame) ?? effect_layer_flake(),
                foil: foil?.record(in: frame) ?? effect_layer_foil(), reserved: (0, 0, 0))
            return unsafe EffectDraw(LayerFunction.finish, finish, payload: lowered.rows, colors: lowered.colors, images: images, reach: reach, spread: spread)
        }
    }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let (source, target) = (try textures.content(), textures.destination)
        switch (foil, flakes) {
        case (nil, nil):
            let rows = unsafe SheetRows([RegionGroup(frame: frame.bounds, outline: outline, style: RegionStyle(surface: surface, styles: styles))], in: frame, stored: target.pixelFormat)
            let reads = UInt32(frame.reads())
            let plan = Pass.Plan(
                size: SIMD2(target.width, target.height), reading: [effect_layer_role.layer: .texture(source), .beside: textures.picture.map { picture in .texture(picture) }],
                writing: [effect_layer_role.picture: .texture(target)], library: .bundle(EffectLibrary.bundle)
            ) { request, storage, bytes, refusal in
                unsafe rows.withLayers { layers in
                    let none = packed_float4(x: 0, y: 0, z: 0, w: 0)
                    let drawing = unsafe effect_layer_drawing(layer: layers[0], margin: none, pixel: rows.pixel, encoding: rows.encoding, reads: reads)
                    return unsafe withUnsafePointer(to: drawing) { drawing in unsafe effect_layer_plan(drawing, request, storage, bytes, refusal) }
                }
            }
            try graph.encode(plan)
        default: try draw(in: frame).encode(source: source, destination: target, in: frame, into: &graph, image: textures.image)
        }
    }

    @unsafe internal func lowered(in frame: EffectFrame) -> Lowered {
        let (size, context) = (frame.bounds.size, frame.context)
        let lighting = surface?.lighting ?? context.lighting ?? LayerLighting()
        let origin = surface?.lighting == nil && context.lighting != nil ? frame.bounds.origin : .zero
        let place = SIMD4(Float(origin.x), Float(origin.y), Float(size.width), Float(size.height))
        let lamps = Array(lighting.lamps.filter { lamp in lamp.intensity > 0 }.prefix(Int(effect_layer_most_lamps)).map { lamp in lamp.record(in: size, context: context) })
        let edge = outline.edge(in: frame)
        let laid = styles.lowered(in: context, lean: lamps.map { lamp in effect_layer_lamp_lean(lamp, place) }.max() ?? 0)
        let light = effect_layer_light(
            room: lighting.room.record(in: context), surroundings: SIMD2(min(max(lighting.room.surroundings, 0), 1), Float(max(lighting.room.reach, 0))), origin: place.lowHalf,
            white: max(lighting.white, 0), lamps: UInt32(lamps.count))
        let drawn = surface ?? LayerSurface(backing: LayerBacking(opacity: 0))
        var material = drawn.material.record(in: context)
        let (backing, frosted) = drawn.backing.record(under: material.ior, in: frame)
        material.roughness = max(material.roughness, frosted)
        let first = Self.bytes(of: edge.regions) + Self.bytes(of: laid.styles) + Self.bytes(of: laid.lines) + Self.bytes(of: lamps) + Self.bytes(of: laid.knots)
        let record = unsafe effect_layer_body(
            material: material, backing: backing, light: light, outline: drawn.profile.record(of: edge, in: frame), front: drawn.front.record(in: context, corners: first),
            back: drawn.back.record(in: context, corners: first + Self.bytes(of: drawn.front.ribs.corners)), glints: drawn.material.glints, content: drawn.content,
            regions: UInt32(edge.regions.count), styles: UInt32(laid.styles.count), lines: UInt32(laid.lines.count), lean: drawn.tilt.slope(in: frame))
        let through = unsafe surface == nil ? 0 : withUnsafePointer(to: record) { body in unsafe effect_layer_body_reach(body) }
        return unsafe Lowered(
            record: record, regions: edge.regions, styles: laid.styles, lines: laid.lines, lamps: lamps, knots: laid.knots, corners: drawn.front.ribs.corners + drawn.back.ribs.corners,
            colors: laid.colors, image: edge.image, reach: max(through, laid.reach), spread: laid.reach)
    }

    private static func bytes<Row>(of rows: [Row]) -> Int { rows.count * MemoryLayout<Row>.stride }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension LayerBody.Lowered {
    fileprivate func spread(in size: CGSize, over pixel: Float) -> CGSize {
        let stretch = unsafe record.outline.stretch
        let swollen = { (factor: Float, side: CGFloat) in CGFloat(max(factor - 1, 0)) * side / 2 }
        let drawn = CGFloat(max(spread, pixel))
        return CGSize(width: drawn + swollen(stretch.x, size.width), height: drawn + swollen(stretch.y, size.height))
    }
}

// --- [SCENES]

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
    public func surfaceLighting(_ lighting: LayerLighting) -> some View { followingPointer { interaction in SurfaceLighting(lighting: lighting, interaction: interaction) } }
}
