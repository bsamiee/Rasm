internal import Color
internal import CoreGraphics
internal import EffectsLayout
internal import Encoding
internal import Foundation
internal import Imaging
public import ImagingLayout
internal import MemberwiseInit
@unsafe @preconcurrency internal import Metal
public import Rendering
public import ShadingLayout
public import SwiftUI
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable @MemberwiseInit(.public) public struct PixelSort: RenderedEffect, WarpStep {
    @TaggedCodable(tag: "kind") public enum Path: Equatable, Sendable {
        case line(_ angle: Angle)
        case motion(_ vectors: Warp.Motion.Vectors, field: shading_motion_field)

        fileprivate var angle: Angle? {
            switch self {
            case .line(let angle): angle
            case .motion(let vectors, _): vectors.isWhole ? .zero : nil
            }
        }

        fileprivate var drivers: EffectDriver {
            switch self {
            case .line: []
            case .motion(let vectors, _): vectors.drivers
            }
        }

        fileprivate var step: Int {
            switch self {
            case .line: 1
            case .motion: Int(imaging_sort_heading_cell)
            }
        }

        fileprivate func headings(in frame: EffectFrame) throws(RenderingError) -> (rows: [SIMD4<Float>], columns: Int) {
            switch self {
            case .line: return ([], 0)
            case .motion(let vectors, let field):
                switch try vectors.rows(in: frame) {
                case nil: throw .textureInputs
                case let held?:
                    let laid = field.laid(held.texels, columns: held.columns, over: frame.bounds.size.extent) { way, trust in simd_length_squared(way) > 0 ? trust * simd_normalize(way) : .zero }
                    return (laid, held.columns)
                }
            }
        }
    }

    public var measure: imaging_measure = .light
    public var low: Float = 0.2
    public var high: Float = 0.85
    public var isInStops: Bool = false
    public var path: Path = .line(.zero)
    public var isDescending: Bool = false
    public var length: EffectLength? = nil
    public var raggedness: Float = 0
    public var jitter: Float = 0
    public var share: Varying = 1
    public var margin: Float = 0
    public var hold: Double = 0
    public var seed: UInt32 = 0

    public var appliesLimit: Bool { true }
    public var drivers: EffectDriver { path.drivers.union(share.drivers).union(hold > 0 ? .clock : []) }

    private var window: PictureWindows.Reach { margin > 0 || hold > 0 ? .whole : PictureWindows.Reach(margin: .zero, step: path.step) }

    private func record(in frame: EffectFrame, share: Double, encoding: shading_color_encoding) -> imaging_spans? {
        let pixels = length.flatMap { length in UInt32(exactly: (frame.points(length) / Double(frame.context.pixelLength)).rounded(.up)) }
        return path.angle.map { angle in
            imaging_spans(
                measure: measure, encoding: encoding, light: imaging_light_weights(Gamut.sRGB.luminanceWeights), stops: isInStops ? 1 : 0, low: low, high: high, margin: margin,
                descending: isDescending ? 1 : 0, jitter: jitter, length: pixels ?? 0, raggedness: raggedness, angle: Float(angle.radians), share: Float(share),
                seed: shading_random_seed(seed: seed, stream: "pixel-sort"))
        }
    }

    // --- [VIEWS]

    private func farthest(_ record: imaging_spans, in frame: EffectFrame) -> (pixels: SIMD2<Float>, run: Float) {
        switch path {
        case .line:
            let reach: SIMD2<Float> = imaging_sort_reach(record, 0)
            let extent = (frame.bounds.size.extent / Float(frame.context.pixelLength)).rounded(.up)
            let run = min(reach.max(), reach.y > reach.x ? extent.y : extent.x)
            return (reach / reach.max() * run + 1, run)
        case .motion: return (imaging_sort_reach(record, 1) + 1, 0)
        }
    }

    public func draw(in frame: EffectFrame) -> EffectDraw {
        let headings: (rows: [SIMD4<Float>], columns: Int, refusal: RenderingError?) =
            switch Result(catching: { () throws(RenderingError) in try path.headings(in: frame) }) {
            case .success(let held): (held.rows, held.columns, nil)
            case .failure(let refusal): ([], 0, refusal)
            }
        return record(in: frame, share: share.value, encoding: frame.context.destination.displayEncoding).map { record in
            let (pixels, run) = farthest(record.held, in: frame)
            let plane = effect_plane(width: UInt32(headings.columns), height: UInt32(headings.rows.count / max(1, headings.columns)), source: .rows, level: 0)
            let isHeld = margin > 0 || hold > 0
            return EffectDraw(
                effect_sort(spans: record, headings: plane), members: share.members(at: \.spans.share), payload: RecordRows(headings.rows),
                reach: CGSize(simd_min(pixels * Float(frame.context.pixelLength), frame.bounds.size.extent)),
                refusal: isHeld ? .textureInputs : headings.refusal ?? (run > Float(imaging_spans.view_run) ? .samplingExtent : nil), refusals: unsafe imaging_sort.refusals(of: hold, at: \.hold))
        } ?? .unchanged
    }

    public func refusals(in frame: EffectFrame) -> [RenderingError.Refusal] { refusals(of: draws(in: frame)) }

    // --- [STEPS]

    private func map(moving moves: (any MTLTexture)? = nil, in frame: EffectFrame) -> WarpMap? {
        record(in: frame, share: 1, encoding: frame.context.destination.displayEncoding).map { record in
            WarpMap(
                moving: moves, farthest: farthest(record.held, in: frame).pixels, measures: window, refusals: unsafe record.refusals + imaging_sort.refusals(of: hold, at: \.hold), in: frame)
        }
    }

    public func maps(in frame: EffectFrame) -> [WarpMap] { [map(in: frame)].compactMap(\.self) }

    public func laid(after earlier: Warp, over textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) -> any WarpStep {
        let draft = try earlier.draft(over: textures, in: frame, into: &graph)
        let moves = try graph.effectTexture(like: draft, format: .rg32Float, label: "Warp.Sort")
        switch (record(in: frame, share: 1, encoding: frame.context.destination.stored(in: draft.pixelFormat).displayEncoding), map(moving: moves, in: frame)) {
        case (let record?, let map?):
            let sorted = try plan(record.held, of: draft, moves: moves, over: textures, in: frame, into: &graph)
            try graph.encode([.plan(sorted)])
            return Warp.Laid(map: map, share: share)
        case (nil, _), (_, nil): return self
        }
    }

    // --- [TEXTURES]

    private func motion(over textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) -> (picture: any MTLTexture, field: shading_motion_field)? {
        switch path {
        case .line: nil
        case .motion(.picture(let picture), let field): try graph.motion(laying: picture, by: field, over: textures, in: frame)
        case .motion(.grid(let texels, let columns), let field):
            try graph.motion(
                laying: .texture(
                    textures.session.instance(ObjectIdentifier(Path.self)).resources(of: Self.self, for: (texels, columns), in: graph) { allocator throws(RenderingError) in
                        let table = try ImageGPU.table(texels, on: allocator.device, rowWidth: columns)
                        allocator.track(table)
                        return table
                    }), by: field, over: textures, in: frame)
        }
    }

    private func plan(
        _ record: imaging_spans, of scene: any MTLTexture, share: (any MTLTexture)? = nil, into picture: (any MTLTexture)? = nil, moves: (any MTLTexture)? = nil, over textures: EffectTextures,
        in frame: EffectFrame, into graph: inout PassGraph
    ) throws(RenderingError) -> Pass.Plan {
        let origin = frame.part?.origin ?? .init()
        let runs = try textures.session.resources(of: Self.self, for: (scene.width, scene.height, origin.x, origin.y), in: graph) { _ in TimedStream() }
        let interval = runs.interval(to: frame.context.time, in: &graph)
        let motion = try motion(over: textures, in: frame, into: &graph)
        return record.plan(
            of: scene, along: motion, share: share, hold: unsafe imaging_sort.held(Float(hold), at: \.hold), interval: Float(interval), from: origin, into: picture, moves: moves,
            stream: runs.stream)
    }

    public func reach(in frame: EffectFrame) throws(RenderingError) -> PictureWindows.Reach { try reach(of: draws(in: frame), in: frame) + window }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let source = try textures.content()
        let limit = try textures.share(of: share, in: frame, into: &graph)
        let primaries = frame.context.destination.stored(in: source.pixelFormat).displayEncoding.primaries
        switch record(in: frame, share: limit.value, encoding: shading_color_encoding(primaries: primaries, transfer: .linear)) {
        case nil: try graph.transferEffect(source, into: textures.destination, context: frame.context)
        case let record?:
            try EffectLibrary.filter(Self.self, source: source, destination: textures.destination, context: frame.context, session: textures.session, into: &graph) {
                input, output, graph throws(RenderingError) in [.plan(try plan(record.held, of: input, share: limit.picture, into: output, over: textures, in: frame, into: &graph))]
            }
        }
    }
}
