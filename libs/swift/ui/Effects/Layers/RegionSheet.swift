internal import Algorithms
internal import EffectsLayout
internal import Encoding
internal import Foundation
internal import Imaging
internal import MemberwiseInit
@unsafe @preconcurrency internal import Metal
public import Rendering
internal import ShadingLayout
internal import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable @MemberwiseInit(.public) public struct RegionSheet: ComputeEffect {
    public var groups: [RegionGroup]

    public var drivers: EffectDriver { groups.reduce([]) { held, group in held.union(group.drivers) } }
    public var authoredColors: [EffectColor] { groups.flatMap(\.authoredColors) }
    public var withoutTransparency: Self { Self(groups: groups.enumerated().map { index, group in group.solid(over: groups.prefix(index).contains { below in below.covers(group) }) }) }

    public func refusals(in frame: EffectFrame) -> [RenderingError.Refusal] {
        groups.flatMap { group in group.body.refusals(in: EffectFrame(bounds: group.frame, context: frame.context, budget: frame.budget)) }
    }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let target = textures.destination
        switch textures.source {
        case let source? where source !== target: try graph.encode(ImagePresentation(blend: .disabled).passes(source, into: target))
        case .some, nil: ()
        }
        let runs = try groups.filter(\.isDrawable).map { group throws(RenderingError) in
            var drawn = group
            drawn.picture = try group.picture.map { picture throws(RenderingError) in
                .picture(.texture(try picture.drawn(over: group.frame.size, in: frame, by: textures, into: &graph)))
            }
            drawn.distances = try graph.texture(of: group.distances?.holding(.data), over: textures, in: frame).map { distances in .texture(distances) }
            return drawn
        }.runs
        switch (textures.source, runs.isEmpty) {
        case (nil, true): try graph.renderPass(descriptor: .color(target, load: .clear), label: "Effects.Clear") { _ in }
        default: ()
        }
        _ = try runs.enumerated().map { index, run throws(RenderingError) in try graph.encode(Self.plan(of: run, onto: target, isCleared: index == 0 && textures.source == nil, in: frame)) }
    }

    private static func plan(of groups: [RegionGroup], onto target: any MTLTexture, isCleared: Bool, in frame: EffectFrame) -> Pass.Plan {
        let rows = unsafe SheetRows(groups, in: frame, stored: target.pixelFormat)
        let pictures = rows.pictures.enumerated().compactMap { index, picture in
            effect_layer_sheet_role(rawValue: effect_layer_sheet_role.pictures.rawValue + UInt32(index)).map { role in (role, Pass.Plan.Resource?.some(.texture(picture))) }
        }
        return Pass.Plan(
            size: SIMD2(target.width, target.height), reading: Dictionary(uniqueKeysWithValues: pictures), writing: [effect_layer_sheet_role.target: .texture(target)],
            library: .bundle(EffectLibrary.bundle)
        ) { request, storage, bytes, refusal in unsafe rows.withSheet(isCleared: isCleared) { sheet in unsafe effect_layer_sheet_plan(sheet, request, storage, bytes, refusal) } }
    }
}

extension [RegionGroup] {
    fileprivate var runs: [[RegionGroup]] {
        let counted = reductions((run: 0, held: Set<ObjectIdentifier>())) { state, group in
            let own = Set(group.textures.map { picture in ObjectIdentifier(picture) })
            let joined = state.held.union(own)
            return joined.count <= Int(effect_layer_most_pictures) ? (run: state.run, held: joined) : (run: state.run + 1, held: own)
        }
        return Array(zip(self, counted.dropFirst())).chunked { left, right in left.1.run == right.1.run }.map { run in run.map(\.0) }
    }
}

private struct RowList<Row: BitwiseCopyable & Sendable>: Sendable {
    private let rows: [Row]
    private let starts: [Int]

    init(_ lists: [[Row]]) {
        var rows = lists.flatMap(\.self)
        _ = RecordLayout(of: Row.self).hold(&rows)
        self.rows = rows
        starts = lists.map(\.count).reductions(0) { start, count in start + count }
    }

    func count(at index: Int) -> UInt32 { UInt32(starts[index + 1] - starts[index]) }

    @unsafe func withPlaces<Value>(_ body: ([UnsafePointer<Row>?]) -> Value) -> Value {
        rows.withUnsafeBufferPointer { held in unsafe body(starts.map { start in unsafe held.baseAddress.map { first in unsafe first + start } }) }
    }
}

extension Data {
    fileprivate var words: [UInt32] {
        let stride = MemoryLayout<UInt32>.stride
        var words = [UInt32](repeating: 0, count: (count + stride - 1) / stride)
        _ = words.withUnsafeMutableBytes { place in unsafe copyBytes(to: place) }
        return words
    }
}

internal struct SheetRows: Sendable {
    let pictures: [any MTLTexture]
    let pixel: Float
    let encoding: shading_color_encoding
    private let groups: [RegionGroup]
    private let corner: CGSize
    private let openings: [Float]
    private let bodies: Data
    private let regions: RowList<effect_layer_region>
    private let sides: RowList<effect_layer_side>
    private let styles: RowList<effect_layer_style>
    private let lines: RowList<effect_layer_line>
    private let lamps: RowList<metal_light>
    private let knots: RowList<field_knot>
    private let corners: RowList<field_section_corner>
    private let colors: RowList<SIMD4<Float16>>
    private let tiles: RowList<UInt32>

    init(_ stated: [RegionGroup], in frame: EffectFrame, stored format: MTLPixelFormat) {
        let context = frame.context
        let lowered = unsafe stated.map { group in unsafe group.body.lowered(in: EffectFrame(bounds: group.frame, context: context, budget: frame.budget)) }
        pictures = Array(stated.flatMap(\.textures).uniqued { picture in ObjectIdentifier(picture) })
        pixel = Float(context.pixelLength)
        encoding = context.destination.stored(in: format).displayEncoding
        groups = stated
        corner = frame.canvas.map { canvas in CGSize(width: frame.bounds.minX - canvas.minX, height: frame.bounds.minY - canvas.minY) } ?? .zero
        openings = unsafe zip(stated, lowered).map { group, layer in unsafe group.opening(around: layer.edge.regions) }
        bodies = unsafe RecordRows(lowered.map { layer in unsafe layer.record }).bytes
        regions = unsafe RowList(lowered.map { layer in unsafe layer.edge.regions })
        sides = unsafe RowList(lowered.map { layer in unsafe layer.edge.sides })
        styles = unsafe RowList(lowered.map { layer in unsafe layer.styles })
        lines = unsafe RowList(lowered.map { layer in unsafe layer.lines })
        lamps = unsafe RowList(lowered.map { layer in unsafe layer.lamps })
        knots = unsafe RowList(lowered.map { layer in unsafe layer.knots })
        corners = unsafe RowList(lowered.map { layer in unsafe layer.corners })
        colors = unsafe RowList(lowered.map { layer in unsafe layer.colors.map { color in SIMD4<Float16>(EffectDraw.stored(color, in: context, for: format)) } })
        tiles = unsafe RowList(lowered.map { layer in unsafe layer.tile.words })
    }

    private func number(of picture: (any MTLTexture)?) -> UInt32 { picture.flatMap { held in pictures.firstIndex { place in place === held } }.map { index in UInt32(index + 1) } ?? 0 }

    @unsafe func withSheet<Value>(isCleared: Bool, _ body: (UnsafePointer<effect_layer_sheet>) -> Value) -> Value {
        unsafe withLayers { layers in
            layers.withUnsafeBufferPointer { layers in
                let placed = unsafe groups.indices.compactMap { index in unsafe layers.baseAddress.map { first in unsafe self.placed(at: index, drawing: first + index) } }
                return placed.withUnsafeBufferPointer { placed in
                    let sheet = unsafe effect_layer_sheet(groups: placed.baseAddress, group_count: placed.count, pixel: pixel, encoding: encoding, cleared: isCleared ? 1 : 0, reserved: 0)
                    return withUnsafePointer(to: sheet, body)
                }
            }
        }
    }

    @unsafe private func placed(at index: Int, drawing layer: UnsafePointer<effect_layer>) -> effect_layer_placed {
        let (group, frame) = (groups[index], groups[index].frame.offsetBy(dx: corner.width, dy: corner.height))
        let backing = group.style.surface?.backing ?? LayerBacking()
        return unsafe effect_layer_placed(
            rectangle: SIMD4(Float(frame.minX), Float(frame.minY), Float(frame.width), Float(frame.height)), layer: layer, opening: openings[index], opacity: Float(min(max(group.opacity, 0), 1)),
            picture: number(of: group.picture?.held), beside: number(of: group.distances?.held), across: backing.across, down: backing.down)
    }

    @unsafe private func body(at index: Int, corners: UnsafePointer<field_section_corner>?) -> effect_layer_body {
        var body = unsafe bodies.withUnsafeBytes { bytes in unsafe bytes.loadUnaligned(fromByteOffset: index * MemoryLayout<effect_layer_body>.stride, as: effect_layer_body.self) }
        unsafe body.front.pressing.corners.first = corners
        unsafe body.back.pressing.corners.first = unsafe corners.map { first in unsafe first + Int(body.front.pressing.corners.count) }
        unsafe body.outline.corners.first = unsafe body.back.pressing.corners.first.map { first in unsafe first + Int(body.back.pressing.corners.count) }
        return unsafe body
    }

    @unsafe func withLayers<Value>(_ body: ([effect_layer]) -> Value) -> Value {
        unsafe regions.withPlaces { regions in
            unsafe styles.withPlaces { styles in
                unsafe lines.withPlaces { lines in
                    unsafe lamps.withPlaces { lamps in
                        unsafe knots.withPlaces { knots in
                            unsafe corners.withPlaces { corners in
                                unsafe sides.withPlaces { sides in
                                    unsafe colors.withPlaces { colors in
                                        unsafe tiles.withPlaces { tiles in
                                            unsafe body(
                                                groups.indices.map { index in
                                                    let tile = unsafe self.tiles.count(at: index) > 0 ? UnsafeRawPointer(tiles[index])?.assumingMemoryBound(to: metal_surface_tile.self) : nil
                                                    return unsafe effect_layer(
                                                        body: self.body(at: index, corners: corners[index]), regions: regions[index], styles: styles[index], lines: lines[index], lamps: lamps[index],
                                                        knots: knots[index], sides: sides[index], colors: colors[index], tile: tile, knot_count: self.knots.count(at: index),
                                                        side_count: self.sides.count(at: index), color_count: self.colors.count(at: index))
                                                })
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }
}
