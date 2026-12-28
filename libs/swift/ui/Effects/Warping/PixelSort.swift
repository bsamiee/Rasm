public import CoreGraphics
public import EffectsLayout
internal import Imaging
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
internal import ShadingLayout
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

extension WarpEffect {
    @MemberwiseInit(.public) public struct PixelSort: DrawnEffect {
        public var lowThreshold: CGFloat = 0.2
        public var highThreshold: CGFloat = 0.85
        public var spanLength: CGFloat? = nil
        public var axis: Axis = .horizontal
        public var descending: Bool = false
        public var jitter: CGFloat = 0
        public var seed: Int32 = 0
        public var metric: shader_sort_metric = .luma

        private func record(pixel: CGFloat) -> EffectsLayout.shader_pixel_sort? {
            let span: UInt32 =
                spanLength.map { length in
                    let texels = (length / pixel).rounded(.up)
                    return UInt32(texels.isFinite ? min(max(1, texels), CGFloat(Int32.max / 4)) : 1)
                } ?? 0
            let record = EffectsLayout.shader_pixel_sort(
                seed: metal_seed_parameters(seed: seed, period: 0, stream: 0), vertical: axis == .vertical ? 1 : 0, low: Float(lowThreshold), high: Float(highThreshold),
                jitter: jitter.isFinite ? Float(min(max(0, jitter), 1)) : 0, span: span, descending: descending ? 1 : 0, metric: metric)
            return jitter.isFinite && (spanLength.map { $0.isFinite && $0 > 0 } ?? true) ? record : nil
        }

        public func draw(in size: CGSize, context: EffectContext, budget _: EffectBudget) -> EffectDraw {
            let along: SIMD2<Float> = axis == .vertical ? SIMD2(0, 1) : SIMD2(1, 0)
            return record(pixel: context.pixelLength).map { record in
                let pixel = Float(context.pixelLength)
                let extent = axis == .vertical ? Float(size.height) : Float(size.width)
                let span = Float(record.span)
                let run = min((extent / pixel).rounded(.up), record.span == 0 ? .infinity : span + 2 * (0.5 * span * record.jitter).rounded(.up))
                let failure: InlinePass.Requirement? = run > Float(shader_pixel_sort_view_run) ? .samplingExtent : nil
                return EffectDraw(warp: .pixelSort, record, reach: along * min(run * pixel, extent), inlineFailure: failure)
            } ?? .unchanged
        }

        public func encode(
            source: any MTLTexture, image _: (any MTLTexture)?, destination: any MTLTexture, context: EffectContext, budget: EffectBudget, session: ComputeEffectSession, into graph: inout PassGraph
        ) throws(RenderingError) { try encode(source: source, destination: destination, limit: nil, coverage: nil, context: context, budget: budget, session: session, into: &graph) }

        public func encode(
            source: any MTLTexture, image _: (any MTLTexture)?, destination: any MTLTexture, limitedBy limit: EffectLimit, coverage: Coverage.Raster?, context: EffectContext, budget: EffectBudget,
            session: ComputeEffectSession, into graph: inout PassGraph
        ) throws(RenderingError) { try encode(source: source, destination: destination, limit: limit, coverage: coverage, context: context, budget: budget, session: session, into: &graph) }

        private func encode(
            source: any MTLTexture, destination: any MTLTexture, limit: EffectLimit?, coverage: Coverage.Raster?, context: EffectContext, budget: EffectBudget, session: ComputeEffectSession,
            into graph: inout PassGraph
        ) throws(RenderingError) {
            let output = context.destination.stored(in: destination.pixelFormat)
            switch (isEnabled(context: context, budget: budget), record(pixel: context.pixelLength)) {
            case (false, _), (true, nil): try graph.transferEffect(source, into: destination, context: context)
            case (true, let record?):
                try destination.requireExtent(of: [source])
                let mask = try limit.map { limit throws(RenderingError) in try limit.prepare(coverage, over: destination, context: context, session: session, into: &graph) }
                let (length, count) = axis == .vertical ? (source.height, source.width) : (source.width, source.height)
                let (places, keys, sorted) = try session.resources(of: Self.self, for: (count, length), in: graph) { allocator throws(RenderingError) in
                    (
                        try allocator.texture(width: length, height: count, pixelFormat: .r32Float, label: "Warp.SortPlaces"),
                        try allocator.texture(width: length, height: count, pixelFormat: .rgba32Float, label: "Warp.SortKeys"),
                        try allocator.texture(width: length, height: count, pixelFormat: .r32Float, label: "Warp.SortedPlaces")
                    )
                }
                let frame = shader_effect_frame(context, in: source.pixelFormat, size: 0)
                let measure = EffectLibrary.pass("pixel_sort_keys", textures: [places, keys, source], buffers: [.value(frame.encoding), .value(record)])
                let overlaps = [source, mask?.texture].compactMap(\.self).contains { StorageIdentity.overlaps($0, destination) }
                let target = try overlaps ? graph.effectTexture(like: destination, label: "Warp.SortDestination") : destination
                let gather = EffectLibrary.pass(
                    "pixel_sort_gather", textures: [target, source, sorted, mask?.texture],
                    buffers: [.value(record), .value(frame), .value(output.displayEncoding), .value(mask?.record ?? EffectLimit(least: 1).record(at: context.time))])
                try EffectLibrary.encode([measure] + ImageSorting.rows(of: places, by: keys, into: sorted) + [gather], into: &graph, label: "Effects.pixel_sort")
                try graph.encode(target === destination ? [] : ImagePresentation.copy(target, into: destination))
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SurfaceEffect where Self == WarpEffect.PixelSort { public static var pixelSort: Self { Self() } }
