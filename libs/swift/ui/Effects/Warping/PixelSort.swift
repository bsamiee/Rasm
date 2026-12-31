internal import Color
internal import EffectsLayout
internal import Encoding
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

        fileprivate var angle: Angle {
            switch self {
            case .line(let angle): angle
            case .motion: .zero
            }
        }

        fileprivate var plane: WarpMap.Plane? {
            switch self {
            case .line: nil
            case .motion(let vectors, _): vectors.plane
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
    public var drivers: EffectDriver { (path.plane?.drivers ?? []).union(share.drivers).union(hold > 0 ? .clock : []) }
    public var authoredColors: [EffectColor] { (path.plane?.authoredColors ?? []) + share.authoredColors }

    private var window: PictureWindows.Reach { margin > 0 || hold > 0 ? .whole : PictureWindows.Reach(margin: .zero, step: path.step) }

    private func longest(in frame: EffectFrame) throws(RenderingError) -> UInt32 {
        try length.map { length throws(RenderingError) in
            let pixels = frame.pixels(length).rounded(.up)
            try RenderingError.require(pixels >= 1, .unfit, at: "length", stating: "A run holds a pixel at least, and a length left out holds every one")
            try RenderingError.require(none: imaging_spans.refusals(of: pixels, at: \.length))
            return UInt32(pixels)
        } ?? 0
    }

    private func record(in frame: EffectFrame, share: Double = 1, space: PixelColorSpace) throws(RenderingError) -> imaging_spans {
        imaging_spans(
            measure: measure, encoding: space.displayEncoding, light: imaging_light_weights(space.gamut.luminanceWeights), stops: isInStops ? 1 : 0, low: low, high: high, margin: margin,
            descending: isDescending ? 1 : 0, jitter: jitter, length: try longest(in: frame), raggedness: raggedness, angle: Float(path.angle.radians), share: Float(share),
            seed: shading_random_seed(seed: seed, stream: "pixel-sort"))
    }

    private func farthest(_ record: imaging_spans, in frame: EffectFrame) -> (pixels: SIMD2<Float>, run: Float) {
        switch path {
        case .line:
            let (reach, extent): (SIMD2<Float>, SIMD2<Float>) = (imaging_sort_reach(record, 0), SIMD2<Float>(frame.pixels))
            let longest = reach.max()
            let run = min(longest, reach.y > reach.x ? extent.y : extent.x)
            return (reach * (longest > 0 ? run / longest : 0) + 1, run)
        case .motion: return (imaging_sort_reach(record, 1) + 1, 0)
        }
    }

    // --- [VIEWS]

    public func draw(in frame: EffectFrame) -> EffectDraw {
        let headings: (rows: [SIMD4<Float>], columns: Int, refusal: RenderingError?) =
            switch Result(catching: { () throws(RenderingError) in try path.headings(in: frame) }) {
            case .success(let held): (held.rows, held.columns, nil)
            case .failure(let refusal): ([], 0, refusal)
            }
        switch Result(catching: { () throws(RenderingError) in try record(in: frame, share: share.value, space: frame.context.destination) }) {
        case .failure(let refusal): return EffectDraw.unchanged.refused(by: refusal)
        case .success(let record):
            let (pixels, run) = farthest(record.held, in: frame)
            let plane = effect_plane(width: UInt32(headings.columns), height: UInt32(headings.rows.count / max(1, headings.columns)), source: .rows, level: 0)
            return EffectDraw(
                effect_sort(spans: record, headings: plane), members: share.members(at: \.spans.share), payload: RecordRows(headings.rows),
                reach: CGSize(simd_min(pixels * frame.pixelSize.extent, frame.bounds.size.extent)),
                refusal: margin > 0 || hold > 0 ? .textureInputs : headings.refusal ?? (run > Float(imaging_spans.view_run) ? .samplingExtent : nil),
                refusals: unsafe imaging_sort.refusals(of: hold, at: \.hold))
        }
    }

    public func refusals(in frame: EffectFrame) -> [RenderingError.Refusal] { refusals(of: draws(in: frame)) }

    // --- [STEPS]

    public func maps(in frame: EffectFrame) -> [WarpMap] {
        switch Result(catching: { () throws(RenderingError) in try map(in: frame) }) {
        case .success(let map): [map]
        case .failure(let refusal): [.refused(refusal, in: frame)]
        }
    }

    public func laid(after earlier: Warp, over textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) -> any WarpStep {
        let draft = try earlier.draft(over: textures, in: frame, into: &graph)
        let moves = try graph.effectTexture(like: draft, format: .rg32Float, label: "Warp.Sort")
        let record = try record(in: frame, space: frame.context.destination.stored(in: draft.pixelFormat))
        try graph.encode([.plan(try plan(record.held, of: draft, moves: moves, over: textures, in: frame, into: &graph))])
        return Warp.Laid(map: try map(moving: moves, in: frame), share: share)
    }

    private func map(moving moves: (any MTLTexture)? = nil, in frame: EffectFrame) throws(RenderingError) -> WarpMap {
        let record = try record(in: frame, space: frame.context.destination)
        return WarpMap(moving: moves, farthest: farthest(record.held, in: frame).pixels, measures: window, refusals: unsafe record.refusals + imaging_sort.refusals(of: hold, at: \.hold), in: frame)
    }

    // --- [TEXTURES]

    public func reach(in frame: EffectFrame) throws(RenderingError) -> PictureWindows.Reach { try reach(of: draws(in: frame), in: frame) + window }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let space = frame.context.working(for: try textures.content())
        try textures.drawing(share: share, in: frame, into: &graph) { share, textures, frame, graph throws(RenderingError) in
            let record = try record(in: frame, share: share.value, space: space).held
            try textures.filter(in: frame, into: &graph) { input, output, graph throws(RenderingError) in
                [.plan(try plan(record, of: input, share: share.picture, picture: output, over: textures, in: frame, into: &graph))]
            }
        }
    }

    private func plan(
        _ record: imaging_spans, of scene: any MTLTexture, share: (any MTLTexture)? = nil, picture: (any MTLTexture)? = nil, moves: (any MTLTexture)? = nil, over textures: EffectTextures,
        in frame: EffectFrame, into graph: inout PassGraph
    ) throws(RenderingError) -> Pass.Plan {
        let origin = frame.part?.origin ?? .init()
        let runs = try textures.session.resources(
            of: Self.self, for: .init(path.step, scene.width, scene.height, origin.x, origin.y, record.encoding.primaries.rawValue, record.encoding.transfer.rawValue), in: graph
        ) { _ in TimedStream() }.proposed(at: frame.context.time, in: &graph)
        let motion = try motion(over: textures, in: frame, into: &graph)
        return record.plan(
            of: scene, along: motion, share: share, hold: unsafe imaging_sort.held(Float(hold), at: \.hold), interval: Float(runs.interval), from: origin, into: picture, moves: moves,
            stream: runs.stream)
    }

    private func motion(over textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) -> (picture: any MTLTexture, field: shading_motion_field)? {
        switch path {
        case .line: nil
        case .motion(.picture(let picture), let field): try graph.motion(laying: picture, by: field, over: textures, in: frame)
        case .motion(.grid(let texels, let columns), let field):
            try graph.motion(
                laying: .texture(
                    textures.session.instance(ObjectIdentifier(Path.self)).resources(of: Self.self, for: .init(texels, columns), in: graph) { allocator throws(RenderingError) in
                        let table = try ImageColorTable(texels, on: allocator.device, rowWidth: columns).texture
                        allocator.track(table)
                        return table
                    }), by: field, over: textures, in: frame)
        }
    }
}
