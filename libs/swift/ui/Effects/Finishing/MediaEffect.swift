internal import Color
public import CoreGraphics
internal import Imaging
public import ImagingLayout
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
internal import ShadingLayout
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

internal enum MediaFunction: String, EffectFunction {
    case dither

    var usage: Shader.UsageType { .colorEffect }
}

public enum MediaEffect: Sendable {
    public enum DitherMode: Equatable, Sendable {
        case bayer(doublings: UInt32 = 2)
        case blueNoise
        case whiteNoise
    }

    @MemberwiseInit(.public) public struct Dither: DrawnEffect {
        public var levels: CGFloat = 6
        public var spread: CGFloat = 0.85
        public var mode: DitherMode = .blueNoise
        public var seed: UInt32 = 1
        public var rate: Double = 0
        public var thresholds: Image? = nil

        public var drivers: EffectDriver { rate > 0 ? .clock : [] }

        public func draw(in frame: EffectFrame) -> EffectDraw {
            let period = rate > 0 ? seed &+ frame.context.period(rate) : seed
            let pattern: Dither_parameters =
                switch (thresholds, mode) {
                case (.some, _): .init(.threshold_code_picture, period: period)
                case (nil, .bayer(let doublings)): .init(.threshold_code_dispersed, period: period, doublings: min(doublings, 8))
                case (nil, .blueNoise): .init(.threshold_code_sequence, period: period)
                case (nil, .whiteNoise): .init(.threshold_code_white, period: period)
                }
            let record = Quantized(max_code: Float(max(2, levels)) - 1, amount: Float(min(max(spread, 0), 2)), evenness: 0, kept_hue: 0, curve: .linear, mixture: 0, dither: pattern)
            return EffectDraw(MediaFunction.dither, record, images: [thresholds])
        }
    }

    @MemberwiseInit(.public) public struct Halftone: ComputeEffect {
        public var screens: ImagePrint.Screens
        public var corner: SIMD2<Float>? = nil

        public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
            let source = try textures.content()
            let step = ColorDrawing.Step(UInt32.zero) { _ in .halftone(screens, corner: corner) }
            try ColorDrawing("halftone", in: .linear, steps: [step]).encode(source: source, destination: textures.destination, context: frame.context, session: textures.session, into: &graph)
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SurfaceEffect where Self == MediaEffect.Dither { public static var dither: Self { Self() } }
