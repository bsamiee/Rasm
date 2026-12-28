internal import Color
public import CoreGraphics
internal import EffectsLayout
internal import Imaging
public import ImagingLayout
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
internal import ShadingLayout
public import SwiftUI
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct PixelSort: DrawnEffect {
    public var lowThreshold: CGFloat = 0.2
    public var highThreshold: CGFloat = 0.85
    public var metric: Sort_metric = .luma
    public var angle: Angle = .zero
    public var descending: Bool = false
    public var jitter: CGFloat = 0
    public var spanLength: CGFloat? = nil
    public var raggedness: CGFloat = 0
    public var seed: Int32 = 0

    private func record(in frame: EffectFrame, encoding: shading_color_encoding) -> Spans_parameters? {
        let texels = spanLength.map { length in (length / frame.context.pixelLength).rounded(.up) }
        let isStated = [lowThreshold, highThreshold, jitter, raggedness, angle.radians, texels ?? 0].allSatisfy(\.isFinite) && (spanLength ?? 1) > 0
        let weights = Gamut.sRGB.luminanceWeights
        return isStated
            ? Spans_parameters(
                metric: metric, style: .linear, encoding: encoding, luminance: .init(weights), low: Float(lowThreshold), high: Float(highThreshold), descending: descending ? 1 : 0,
                jitter: Float(max(0, jitter)), length: texels.map { UInt32(min(max(1, $0), CGFloat(Int32.max / 4))) } ?? 0, raggedness: Float(min(max(0, raggedness), 1)), angle: Float(angle.radians),
                seed: metal_seed_parameters(seed: seed, draw: 0, stream: Spans_parameters.self)) : nil
    }

    private func run(of record: Spans_parameters, in frame: EffectFrame) -> Float {
        let heading = angle.direction
        let extent = frame.bounds.size.extent / Float(frame.context.pixelLength)
        let along = (abs(heading.y) > abs(heading.x) ? extent.y : extent.x).rounded(.up)
        let length = Float(record.length)
        return record.length == 0 ? along : min(along, length + 2 * (0.5 * length * record.raggedness).rounded(.up))
    }

    public func draw(in frame: EffectFrame) -> EffectDraw {
        record(in: frame, encoding: frame.context.destination.displayEncoding).map { record in
            let run = run(of: record, in: frame)
            let reach = simd_abs(angle.direction) * run * Float(frame.context.pixelLength)
            return EffectDraw(
                WarpFunction.sorted, record, reach: simd_min(reach + Float(frame.context.pixelLength), frame.bounds.size.extent),
                inlineFailure: run > Float(Spans_parameters.viewRun) ? .samplingExtent : nil)
        } ?? .unchanged
    }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let source = try textures.content()
        let encoding = frame.context.destination.stored(in: source.pixelFormat).displayEncoding
        switch record(in: frame, encoding: encoding) {
        case nil: try graph.transferEffect(source, into: textures.destination, context: frame.context)
        case let record? where run(of: record, in: frame) <= Float(Spans_parameters.viewRun):
            try draw(in: frame).encode(source: source, destination: textures.destination, context: frame.context, into: &graph)
        case let record?:
            try textures.destination.requireExtent(of: [source])
            try EffectLibrary.filter(Self.self, source: source, destination: textures.destination, context: frame.context, session: textures.session, into: &graph) {
                input, output, graph throws(RenderingError) in
                let moves = try textures.session.resources(of: Self.self, for: (input.width, input.height), in: graph) { allocator throws(RenderingError) in
                    try allocator.texture(width: input.width, height: input.height, pixelFormat: .rg32Float, label: "Warp.SortMoves")
                }
                return try record.moves(of: source, into: moves) + ImageSorting.moved(input, by: moves, into: output)
            }
        }
    }

    public func encode(_ textures: EffectTextures, limitedBy limit: EffectLimit, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let source = try textures.content()
        let encoding = frame.context.destination.stored(in: source.pixelFormat).displayEncoding
        switch record(in: frame, encoding: encoding) {
        case let record? where run(of: record, in: frame) <= Float(Spans_parameters.viewRun):
            let mask = try limit.prepare(textures.mask, over: textures.destination, context: frame.context, session: textures.session, into: &graph)
            try draw(in: frame).encode(source: source, destination: textures.destination, context: frame.context, into: &graph, image: textures.picture, mask: mask)
        case _:
            try limit.composite(source: source, coverage: textures.mask, into: textures.destination, context: frame.context, session: textures.session, graph: &graph) {
                picture, working, graph throws(RenderingError) in
                try encode(EffectTextures(source: source, picture: textures.picture, destination: picture, session: textures.session), in: frame.with(context: working), into: &graph)
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SurfaceEffect where Self == PixelSort { public static var pixelSort: Self { Self() } }
