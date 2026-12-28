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
                seed: metal_seed_parameters(seed: seed, draw: 0, stream: 0), vertical: axis == .vertical ? 1 : 0, low: Float(lowThreshold), high: Float(highThreshold),
                jitter: jitter.isFinite ? Float(min(max(0, jitter), 1)) : 0, span: span, descending: descending ? 1 : 0, metric: metric)
            return jitter.isFinite && (spanLength.map { $0.isFinite && $0 > 0 } ?? true) ? record : nil
        }

        public func draw(in frame: EffectFrame) -> EffectDraw {
            let along: SIMD2<Float> = axis == .vertical ? SIMD2(0, 1) : SIMD2(1, 0)
            return record(pixel: frame.context.pixelLength).map { record in
                let pixel = Float(frame.context.pixelLength)
                let extent = axis == .vertical ? Float(frame.bounds.size.height) : Float(frame.bounds.size.width)
                let span = Float(record.span)
                let run = min((extent / pixel).rounded(.up), record.span == 0 ? .infinity : span + 2 * (0.5 * span * record.jitter).rounded(.up))
                let failure: InlinePass.Requirement? = run > Float(shader_pixel_sort_view_run) ? .samplingExtent : nil
                return EffectDraw(warp: .pixelSort, record, reach: along * min(run * pixel, extent), inlineFailure: failure)
            } ?? .unchanged
        }

        public func encode(_ textures: EffectTextures, image _: (any MTLTexture)?, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
            try encode(textures, limit: nil, coverage: nil, in: frame, into: &graph)
        }

        public func encode(
            _ textures: EffectTextures, image _: (any MTLTexture)?, limitedBy limit: EffectLimit, coverage: Coverage.Raster?, in frame: EffectFrame, into graph: inout PassGraph
        ) throws(RenderingError) { try encode(textures, limit: limit, coverage: coverage, in: frame, into: &graph) }

        private func encode(_ textures: EffectTextures, limit: EffectLimit?, coverage: Coverage.Raster?, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
            let source = try textures.content()
            let output = frame.context.destination.stored(in: textures.destination.pixelFormat)
            switch (isEnabled(context: frame.context, budget: frame.budget), record(pixel: frame.context.pixelLength)) {
            case (false, _), (true, nil): try graph.transferEffect(source, into: textures.destination, context: frame.context)
            case (true, let record?):
                try textures.destination.requireExtent(of: [source])
                let mask = try limit.map { limit throws(RenderingError) in try limit.prepare(coverage, over: textures.destination, context: frame.context, session: textures.session, into: &graph) }
                let (length, count) = axis == .vertical ? (source.height, source.width) : (source.width, source.height)
                let (places, keys, sorted) = try textures.session.resources(of: Self.self, for: (count, length), in: graph) { allocator throws(RenderingError) in
                    (
                        try allocator.texture(width: length, height: count, pixelFormat: .r32Float, label: "Warp.SortPlaces"),
                        try allocator.texture(width: length, height: count, pixelFormat: .rgba32Float, label: "Warp.SortKeys"),
                        try allocator.texture(width: length, height: count, pixelFormat: .r32Float, label: "Warp.SortedPlaces")
                    )
                }
                let placed = shader_effect_frame(frame.context, in: source.pixelFormat, size: 0)
                let measure = EffectLibrary.pass("pixel_sort_keys", textures: [places, keys, source], buffers: [.value(placed.encoding), .value(record)])
                let overlaps = [source, mask?.texture].compactMap(\.self).contains { StorageIdentity.overlaps($0, textures.destination) }
                let target = try overlaps ? graph.effectTexture(like: textures.destination, label: "Warp.SortDestination") : textures.destination
                let gather = EffectLibrary.pass(
                    "pixel_sort_gather", textures: [target, source, sorted, mask?.texture],
                    buffers: [.value(record), .value(placed), .value(output.displayEncoding), .value(mask?.record ?? EffectLimit(least: 1).record(at: frame.context.time))])
                try EffectLibrary.encode([measure] + ImageSorting.rows(of: places, by: keys, into: sorted) + [gather], into: &graph, label: "Effects.pixel_sort")
                try graph.encode(target === textures.destination ? [] : ImagePresentation.copy(target, into: textures.destination))
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SurfaceEffect where Self == WarpEffect.PixelSort { public static var pixelSort: Self { Self() } }
