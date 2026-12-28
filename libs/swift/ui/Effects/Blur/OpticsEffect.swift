internal import Color
public import CoreGraphics
internal import EffectsLayout
internal import Foundation
internal import Imaging
internal import ImagingLayout
internal import Interface
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
internal import ShadingLayout
public import SwiftUI
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

internal enum OpticsFunction: String, EffectFunction {
    case kuwahara
    case sharpen
    case guided = "nearby_guided"

    var usage: Shader.UsageType { .layerEffect }
}

public enum OpticsEffect: Sendable {
    // --- [EFFECTS]

    @MemberwiseInit(.public) public struct AnisotropicKuwahara: RenderedEffect {
        public var radius: Varying = Varying(14.0 / 1080)
        public var uniformity: CGFloat = 10 / 1080
        public var sharpness: CGFloat = 8
        public var eccentricity: CGFloat = 1

        public var drivers: EffectDriver { radius.modulation?.drivers ?? [] }

        private func settings(_ field: shader_varying, shortSide: Double) -> shader_kuwahara {
            shader_kuwahara(radius: field, sharpness: Float(min(max(sharpness, 1), 16)), eccentricity: Float(min(max(0, eccentricity), 2)), uniformity: Float(max(0, uniformity) * shortSide / 3))
        }

        public func draw(in frame: EffectFrame) -> EffectDraw {
            let record = settings(radius.record(at: frame.context.time, scale: frame.bounds.size.shortSide), shortSide: frame.bounds.size.shortSide)
            let support = abs(record.radius.value) * (1 + record.eccentricity)
            let tensor = Float(frame.context.pixelLength) + Float(3).squareRoot() * record.uniformity
            return EffectDraw(OpticsFunction.kuwahara, record, images: [radius.modulation?.picture(in: frame.bounds.size)?.image], reach: .square(max(support, tensor)))
        }

        public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
            let source = try textures.content()
            let (record, maximum) = try OpticsEffect.radius(radius, source: source, image: textures.picture, context: frame.context)
            let field = try record.mask(over: source, image: textures.picture, context: frame.context, session: textures.session, into: &graph)
            try EffectLibrary.filter(Self.self, source: source, destination: textures.destination, context: frame.context, session: textures.session, into: &graph) {
                input, output, _ throws(RenderingError) in
                let side = Float(min(source.width, source.height))
                let filter = settings(record, shortSide: Double(side))
                let brush = imaging_kuwahara(
                    radius: maximum / side, sharpness: filter.sharpness, eccentricity: filter.eccentricity, uniformity: filter.uniformity / side, least: record.least)
                return [.plan(brush.plan(of: input, radii: field, into: output))]
            }
        }
    }

    @MemberwiseInit(.public) public struct AdaptiveSharpen: KernelEffect {
        public var strength: CGFloat = 0.5
        public var radius: CGFloat = 1 / 1080
        public var contrast: ClosedRange<Float>? = 0.2...0.85

        internal func kernel(in size: CGSize) -> Adaptive_sharpen_parameters {
            Adaptive_sharpen_parameters(
                light: .init(Gamut.sRGB.luminanceWeights), amount: Float(min(max(strength, 0), 2)), radius: Float(max(radius, 0) * size.shortSide),
                onset: max(0, contrast?.lowerBound ?? .greatestFiniteMagnitude), ceiling: max(0, contrast?.upperBound ?? .greatestFiniteMagnitude))
        }

        public func draw(in frame: EffectFrame) -> EffectDraw {
            let record = kernel(in: frame.bounds.size)
            return EffectDraw(OpticsFunction.sharpen, record, reach: .square(record.radius))
        }
    }

    @MemberwiseInit(.public) public struct Bilateral: RenderedEffect {
        public var sigma: CGFloat = 0.14
        public var radius: CGFloat = 3
        public var downsample: Int = 1

        public func draw(in _: EffectFrame) -> EffectDraw {
            let deviation = Float(max(0.02, sigma))
            let record = Imaging_guided(guide: .init(light: .init(Gamut.sRGB.luminanceWeights), color: 1, black: 0), tolerance: deviation * deviation, radius: Float(max(radius, 0)))
            return EffectDraw(OpticsFunction.guided, record, reach: .square(record.radius))
        }

        public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
            let source = try textures.content()
            let guided = imaging_guided_filter(radius: max(1, Int((radius / frame.context.pixelLength).rounded())), tolerance: Float(max(0.02, sigma)), reduction: max(1, downsample))
            try EffectLibrary.filter(Self.self, source: source, image: textures.picture, destination: textures.destination, context: frame.context, session: textures.session, into: &graph) {
                input, output, _ throws(RenderingError) in [.plan(guided.plan(of: input, guide: textures.picture, into: output))]
            }
        }
    }

    // --- [ENCODING]

    private static func radius(_ radius: Varying, source: any MTLTexture, image: (any MTLTexture)?, context: EffectContext) throws(RenderingError) -> (record: shader_varying, maximum: Float) {
        let pixel = Float(context.pixelLength)
        let record = radius.record(at: context.time, scale: Double(min(source.width, source.height)) * Double(pixel), textured: image != nil)
        let maximum = abs(record.value) / pixel
        try RenderingError.require(maximum.isFinite && maximum < Float(source.device.maximumTexture2DExtent), .parameters)
        return (record, maximum)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension CGSize { fileprivate var shortSide: Double { max(1, min(width, height)) } }

extension SurfaceEffect where Self == OpticsEffect.AnisotropicKuwahara { public static var anisotropicKuwahara: Self { Self() } }
extension SurfaceEffect where Self == OpticsEffect.AdaptiveSharpen { public static var adaptiveSharpen: Self { Self() } }
extension SurfaceEffect where Self == OpticsEffect.Bilateral { public static var bilateral: Self { Self() } }
