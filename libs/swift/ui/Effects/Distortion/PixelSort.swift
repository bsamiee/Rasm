public import CoreGraphics
public import EffectsLayout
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
        public var metric: SortMetric = .luma

        private func record(pixel: CGFloat) -> EffectsLayout.PixelSort? {
            let span: UInt32 =
                spanLength.map { length in
                    let texels = Float(length / pixel).rounded(.up)
                    return UInt32(texels.isFinite ? min(max(1, texels), Float(Int32.max / 4)) : 1)
                } ?? 0
            let record = EffectsLayout.PixelSort(
                seed: SeedParameters(seed: seed, period: 0, stream: 0), vertical: axis == .vertical ? 1 : 0, low: Float(lowThreshold), high: Float(highThreshold),
                jitter: jitter.isFinite ? Float(min(max(0, jitter), 1)) : 0, span: span, descending: descending ? 1 : 0, metric: metric)
            return jitter.isFinite && (spanLength.map { $0.isFinite && $0 > 0 } ?? true) ? record : nil
        }

        public func draw(in size: CGSize, context: EffectContext, budget _: EffectBudget) -> EffectDraw {
            let along: SIMD2<Float> = axis == .vertical ? SIMD2(0, 1) : SIMD2(1, 0)
            return record(pixel: context.pixelLength).map { record in
                let reach = record.span == 0 ? along * size.extent : along * ((Float(record.span) * (1 + record.jitter) + 1) * Float(context.pixelLength))
                return EffectDraw(warp: .pixelSort, record, reach: reach)
            } ?? .unchanged
        }

        public func encode(
            source: any MTLTexture, image: (any MTLTexture)?, destination: any MTLTexture, context: EffectContext, budget: EffectBudget, session: ComputeEffectSession, into graph: inout PassGraph
        ) throws(RenderingError) {
            switch (isEnabled(context: context, budget: budget), record(pixel: context.pixelLength)) {
            case (false, _), (true, nil): try EffectDraw.unchanged.encode(source: source, destination: destination, context: context, into: &graph, image: image)
            case (true, let record?):
                let device = graph.commandQueue.device
                try destination.requireExtent(of: [source])
                try RenderingError.require(session.device === device, .sameDevice)
                let (length, count) = axis == .vertical ? (source.height, source.width) : (source.width, source.height)
                try RenderingError.require(1...EffectsLayout.PixelSort.maximumLineLength ~= length && count > 0, .parameters)
                let padded = DescendingKeySort.paddedLength(for: length)
                let keys = try session.resources(of: Self.self, for: (count, padded), in: graph) { allocator throws(RenderingError) in
                    try allocator.buffer(of: SIMD2<UInt32>.self, count: count * padded, label: "Warp.SortKeys")
                }
                graph.residency.retain(keys)
                let pipeline = try EffectLibrary.computePipeline("pixel_sort_keys", device: device)
                let encoding = context.destination.stored(in: source.pixelFormat).displayEncoding
                let keyPass = Pass(
                    pipeline: pipeline, bindings: Pass.bindings([source], buffers: [.buffer(keys), .value(encoding), .value(record), .value(UInt32(padded))]),
                    grid: .threadgroups(MTLSize(width: count, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: pipeline.threadExecutionWidth, height: 1, depth: 1)))
                let sortPasses = DescendingKeySort.passes(keys, length: padded, runs: count) { kernel, arguments, grid in EffectLibrary.pass(kernel.function, buffers: arguments, grid: grid) }
                let output = context.destination.stored(in: destination.pixelFormat).displayEncoding
                let gatherPass = EffectLibrary.pass(
                    "pixel_sort_gather", textures: [destination, source], buffers: [.buffer(keys), .value(record), .value(UInt32(padded)), .value(encoding), .value(output)])
                try EffectLibrary.encode([keyPass] + sortPasses + [gatherPass], into: &graph, label: "Effects.pixel_sort")
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SurfaceEffect where Self == WarpEffect.PixelSort { public static var pixelSort: Self { Self() } }
