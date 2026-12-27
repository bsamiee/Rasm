public import CoreGraphics
internal import EffectsLayout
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
    internal let frame: EffectsLayout.shader_transition_frame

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
            let samples = UInt32(min(max(1, taps), 256))
            let envelope = 4 * CGFloat(pair.progress) * (1 - CGFloat(pair.progress))
            let footprint = envelope * max(0, radius) * (.pi / CGFloat(samples)).squareRoot()
            var record = shader_camera_transition()
            (record.frame.taps, record.frame.seed, record.frame.highlights) = (samples, seed, Float(max(0, highlightGain)))
            record.frame.shutter.interval = 1
            record.iris = aperture.record
            record.defocus = Float(max(0, radius) / CGFloat(min(pair.output.width, pair.output.height)))
            record.dissolve = 1
            try encodePair(record, frame: pair.frame, from: pair.source, to: pair.destination, into: pair.output, graph: &graph, filtering: footprint)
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
            var record = shader_morph_transition()
            (record.frame.taps, record.frame.shutter.interval) = (1, 1)
            (record.consistency, record.strength) = (Float(max(0.0001, consistency)), transitionProgress(strength))
            record.longest = Float(max(0.0002, maximumTravel))
            try encodePair(record, frame: pair.frame, from: pair.source, to: pair.destination, into: pair.output, graph: &graph, maps: (forward, backward, confidence))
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
            var record = shader_parallax_transition()
            (record.frame.taps, record.frame.shutter.interval) = (1, 1)
            (record.distance, record.angle, record.steps) = (Float(max(0, strength)), Float(direction.radians), UInt32(samples))
            try encodePair(record, frame: pair.frame, from: pair.source, to: pair.destination, into: pair.output, graph: &graph, maps: (from, to, nil))
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension RenderedTransition {
    public func encode(
        from source: any MTLTexture, progress: CGFloat, into output: any MTLTexture, graph: inout PassGraph, to destination: (any MTLTexture)? = nil,
        pixels: (source: metal_pixel_encoding?, destination: metal_pixel_encoding?, output: metal_pixel_encoding?) = (nil, nil, nil), context: EffectContext = .idle, budget: EffectBudget = .full
    ) throws(RenderingError) {
        let frame = EffectsLayout.shader_transition_frame(pixels, progress: transitionProgress(progress), from: source, to: destination, into: output)
        try budget.prefersTransitionCrossfade
            ? ImageTransition.LinearCrossfade().encode(from: source, progress: progress, into: output, graph: &graph, to: destination, pixels: pixels, context: context, budget: budget)
            : encode(TransitionPair(source: source, destination: destination, output: output, context: context, budget: budget, frame: frame), into: &graph)
    }
}
