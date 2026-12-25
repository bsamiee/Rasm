public import CoreGraphics
internal import EffectsLayout
internal import Foundation
@unsafe @preconcurrency public import Metal
public import Rendering
public import ShadingLayout
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public enum RenderedImageTransition: Sendable {
    case bokehDissolve(aperture: Aperture = Aperture(), radius: CGFloat = 33, highlightGain: CGFloat = 0.45, taps: Int = 24, seed: UInt32 = 1)
    case flowMorph(forward: any MTLTexture, backward: any MTLTexture, confidence: (any MTLTexture)? = nil, strength: CGFloat = 1, consistency: CGFloat = 0.015, maximumTravel: CGFloat = 0.4)
    case depthPush(from: any MTLTexture, to: any MTLTexture, direction: Angle = .zero, strength: CGFloat = 80, steps: Int = 24)
    case shardBreak(ShardTransition.Prepared)

    public func encode(
        from source: any MTLTexture, progress: CGFloat, into output: any MTLTexture, graph: inout PassGraph, to destination: (any MTLTexture)? = nil,
        pixels: (source: PixelEncoding?, destination: PixelEncoding?, output: PixelEncoding?) = (nil, nil, nil), context: EffectContext = .idle, budget: EffectBudget = .full
    ) throws(RenderingError) {
        let p = transitionProgress(progress)
        let frame = PairFrame(pixels, progress: p, from: source, to: destination, into: output)
        switch self {
        case _ where budget.prefersTransitionCrossfade:
            try ImageTransition.LinearCrossfade().encode(from: source, progress: progress, into: output, graph: &graph, to: destination, pixels: pixels, context: context, budget: budget)
        case .bokehDissolve(let aperture, let radius, let highlightGain, let taps, let seed):
            let reach = max(0, radius) * max(0, sin(CGFloat(p) * .pi))
            let texels = (2 * ceil(reach / aperture.squeeze) + 1) * (2 * ceil(reach) + 1)
            let samples = UInt32(min(CGFloat(min(max(1, taps), 256)), texels))
            let footprint = reach / (sqrt(CGFloat(samples)) * min(1, aperture.squeeze))
            let record = BokehDissolveRecord(
                iris: aperture.record, radius: Float(reach), level: Float(log2(max(1, footprint))), highlightGain: Float(max(0, highlightGain)),
                phase: Float((Double(seed) * (3 - sqrt(5.0))).truncatingRemainder(dividingBy: 2) * .pi), taps: samples)
            try encodePair("bokeh_dissolve", .value(record), frame: frame, from: source, to: destination, into: output, graph: &graph, filtering: footprint)
        case .flowMorph(let forward, let backward, let confidence, let strength, let consistency, let maximumTravel):
            let record = FlowMorphRecord(consistency: Float(max(0.0001, consistency)), strength: transitionProgress(strength), maximumTravel: Float(max(0.0002, maximumTravel)))
            try encodePair("flow_morph", .value(record), frame: frame, from: source, to: destination, into: output, graph: &graph, maps: (forward, backward, confidence))
        case .depthPush(let fromDepth, let toDepth, let direction, let strength, let steps):
            let samples = min(64, max(4, Int(Double(min(64, max(4, steps))) * budget.sampleScale)))
            let record = DepthPushRecord(distance: Float(max(0, strength)), angle: Float(direction.radians), steps: UInt32(samples))
            try encodePair("depth_push", .value(record), frame: frame, from: source, to: destination, into: output, graph: &graph, maps: (fromDepth, toDepth, nil))
        case .shardBreak(let prepared): try prepared.encode(from: source, to: destination, into: output, frame: frame, context: context, graph: &graph)
        }
    }
}
