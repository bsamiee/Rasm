public import CoreGraphics
internal import EffectsLayout
internal import Foundation
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
public import ShadingLayout
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct TransitionPair: Sendable {
    public let source: any MTLTexture
    public let destination: (any MTLTexture)?
    public let output: any MTLTexture
    public let context: EffectContext
    public let budget: EffectBudget
    internal let frame: PairFrame

    public var progress: Double { Double(frame.progress) }
}

public protocol RenderedTransition: Sendable { func encode(_ pair: TransitionPair, into graph: inout PassGraph) throws(RenderingError) }

public enum RenderedImageTransition: Sendable {
    @MemberwiseInit(.public) public struct BokehDissolve: RenderedTransition {
        public var aperture: Aperture = Aperture()
        public var radius: CGFloat = 33
        public var highlightGain: CGFloat = 0.45
        public var taps: Int = 24
        public var seed: UInt32 = 1

        public func encode(_ pair: TransitionPair, into graph: inout PassGraph) throws(RenderingError) {
            let reach = max(0, radius) * max(0, sin(CGFloat(pair.progress) * .pi))
            let texels = (2 * ceil(reach / aperture.squeeze) + 1) * (2 * ceil(reach) + 1)
            let samples = UInt32(min(CGFloat(min(max(1, taps), 256)), texels))
            let footprint = reach / (sqrt(CGFloat(samples)) * min(1, aperture.squeeze))
            let record = BokehDissolveRecord(
                iris: aperture.record, radius: Float(reach), level: Float(log2(max(1, footprint))), highlightGain: Float(max(0, highlightGain)),
                phase: Float((Double(seed) * (3 - sqrt(5.0))).truncatingRemainder(dividingBy: 2) * .pi), taps: samples)
            try encodePair("bokeh_dissolve", .value(record), frame: pair.frame, from: pair.source, to: pair.destination, into: pair.output, graph: &graph, filtering: footprint)
        }
    }

    @MemberwiseInit(.public) public struct FlowMorph: RenderedTransition {
        public var forward: any MTLTexture
        public var backward: any MTLTexture
        public var confidence: (any MTLTexture)? = nil
        public var strength: CGFloat = 1
        public var consistency: CGFloat = 0.015
        public var maximumTravel: CGFloat = 0.4

        public func encode(_ pair: TransitionPair, into graph: inout PassGraph) throws(RenderingError) {
            let record = FlowMorphRecord(consistency: Float(max(0.0001, consistency)), strength: transitionProgress(strength), maximumTravel: Float(max(0.0002, maximumTravel)))
            try encodePair(
                "flow_morph", .value(record), frame: pair.frame, from: pair.source, to: pair.destination, into: pair.output, graph: &graph, maps: (forward, backward, confidence))
        }
    }

    @MemberwiseInit(.public) public struct DepthPush: RenderedTransition {
        public var from: any MTLTexture
        public var to: any MTLTexture
        public var direction: Angle = .zero
        public var strength: CGFloat = 80
        public var steps: Int = 24

        public func encode(_ pair: TransitionPair, into graph: inout PassGraph) throws(RenderingError) {
            let samples = min(64, max(4, Int(Double(min(64, max(4, steps))) * pair.budget.sampleScale)))
            let record = DepthPushRecord(distance: Float(max(0, strength)), angle: Float(direction.radians), steps: UInt32(samples))
            try encodePair("depth_push", .value(record), frame: pair.frame, from: pair.source, to: pair.destination, into: pair.output, graph: &graph, maps: (from, to, nil))
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension RenderedTransition {
    public func encode(
        from source: any MTLTexture, progress: CGFloat, into output: any MTLTexture, graph: inout PassGraph, to destination: (any MTLTexture)? = nil,
        pixels: (source: PixelEncoding?, destination: PixelEncoding?, output: PixelEncoding?) = (nil, nil, nil), context: EffectContext = .idle, budget: EffectBudget = .full
    ) throws(RenderingError) {
        switch budget.prefersTransitionCrossfade {
        case true: try ImageTransition.LinearCrossfade().encode(from: source, progress: progress, into: output, graph: &graph, to: destination, pixels: pixels, context: context, budget: budget)
        case false:
            let frame = PairFrame(pixels, progress: transitionProgress(progress), from: source, to: destination, into: output)
            try encode(TransitionPair(source: source, destination: destination, output: output, context: context, budget: budget, frame: frame), into: &graph)
        }
    }
}
