internal import EffectsLayout
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
public import ShadingLayout
public import SwiftUI
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

extension FinishingEffect {
    @MemberwiseInit(.public) public struct StructureTensor: Equatable, Sendable {
        public var coherence: Float = 0.5
        public var baseSigma: Float = 0.65
        public var coherenceScale: Float = 1.85

        fileprivate var share: Float { coherence.isFinite ? simd_clamp(coherence, 0, 1) : 0.5 }

        fileprivate func passes(source: any MTLTexture, session: ComputeEffectSession, in graph: borrowing PassGraph) throws(RenderingError) -> (tensor: any MTLTexture, passes: [Pass]) {
            let (width, height) = (source.width, source.height)
            let sigma = max(Float.ulpOfOne, baseSigma) + max(0, coherenceScale) * share
            let fields = try session.resources(of: Self.self, for: (width, height), in: graph) { allocator throws(RenderingError) in
                (
                    tensor: try allocator.texture(width: width, height: height, pixelFormat: .rgba16Float, label: "Finishing.StructureTensor"),
                    smoothed: try allocator.texture(width: width, height: height, pixelFormat: .rgba16Float, label: "Finishing.TensorRows")
                )
            }
            return (
                fields.tensor,
                [
                    EffectLibrary.pass("ink_tensor", textures: [fields.tensor, source]), EffectLibrary.pass("ink_tensor_rows", textures: [fields.smoothed, fields.tensor], buffers: [.value(sigma)]),
                    EffectLibrary.pass("ink_tensor_columns", textures: [fields.tensor, fields.smoothed], buffers: [.value(sigma)])
                ]
            )
        }
    }

    @MemberwiseInit(.public) public struct Contours: ComputeEffect, Equatable {
        public var sharpness: Float
        public var threshold: Float
        public var lineWidth: Float
        public var ink: Color
        public var paper: Color
        public var structure: StructureTensor = StructureTensor()
        public var sharpnessScale: Float = 0.035

        public var authoredColors: Set<Color> { [ink, paper] }

        public func encode(
            source: any MTLTexture, destination: any MTLTexture, context: EffectContext, budget _: EffectBudget, session: ComputeEffectSession, into graph: inout PassGraph
        ) throws(RenderingError) {
            try destination.requireExtent(of: [source])
            try RenderingError.require(
                [sharpness, threshold, lineWidth, sharpnessScale].allSatisfy(\.isFinite) && sharpness > 0 && threshold >= 0 && lineWidth > 0 && sharpnessScale > 0, .parameters)
            let (width, height) = (destination.width, destination.height)
            let response = try session.resources(of: Self.self, for: (width, height), in: graph) { allocator throws(RenderingError) in
                try allocator.texture(width: width, height: height, pixelFormat: .rgba16Float, label: "Finishing.ContourResponse")
            }
            let (tensor, preparation) = try structure.passes(source: source, session: session, in: graph)
            let record = Pass.Argument.value(
                InkContoursRecord(
                    ink: EffectDraw.stored(context.resolveRGBA(ink), in: context, for: destination.pixelFormat),
                    paper: EffectDraw.stored(context.resolveRGBA(paper), in: context, for: destination.pixelFormat), width: simd_clamp(lineWidth, 0.25, Float(max(width, height))), threshold: threshold,
                    softness: sharpnessScale / sharpness, coherence: structure.share))
            let draw = [
                EffectLibrary.pass("ink_response", textures: [response, source, tensor], buffers: [record]),
                EffectLibrary.pass("ink_contours", textures: [destination, source, response], buffers: [record])
            ]
            try EffectLibrary.encode(preparation + draw, into: &graph)
        }
    }

    @MemberwiseInit(.public) public struct HatchLayer: Equatable, Sendable {
        public var angle: Angle
        public var spacing: Float
        public var length: Float
        public var pressure: Float
        public var onset: Float
        public var softness: Float
        public var jitter: Float

        fileprivate func record() throws(RenderingError) -> HatchLayerRecord {
            try RenderingError.require(
                angle.radians.isFinite && [spacing, length, pressure, softness].allSatisfy { value in value.isFinite && value > 0 } && onset.isFinite && jitter.isFinite, .parameters)
            return HatchLayerRecord(
                angle: angle.turned, spacing: max(1, spacing), length: length, pressure: pressure, onset: simd_clamp(onset, 0, 1), softness: softness, jitter: simd_clamp(jitter, 0, 1))
        }
    }

    @MemberwiseInit(.public) public struct Hatching: ComputeEffect, Equatable {
        public var layers: [HatchLayer]
        public var fallbackAngle: Angle
        public var ink: Color
        public var paper: Color
        public var structure: StructureTensor = StructureTensor()
        public var seed: UInt32 = 0
        public var orientationStrength: Float = 1

        public var authoredColors: Set<Color> { [ink, paper] }

        public func encode(
            source: any MTLTexture, destination: any MTLTexture, context: EffectContext, budget _: EffectBudget, session: ComputeEffectSession, into graph: inout PassGraph
        ) throws(RenderingError) {
            try destination.requireExtent(of: [source])
            let strength = orientationStrength.isFinite ? simd_clamp(orientationStrength, 0, 1) : 1
            let strokes = try layers.map { layer throws(RenderingError) in try layer.record() }
            let (tensor, preparation): ((any MTLTexture)?, [Pass]) =
                switch strength > 0 && !layers.isEmpty {
                case true: try structure.passes(source: source, session: session, in: graph)
                case false: (nil, [])
                }
            let record = ImageHatchRecord(
                ink: EffectDraw.stored(context.resolveRGBA(ink), in: context, for: destination.pixelFormat),
                paper: EffectDraw.stored(context.resolveRGBA(paper), in: context, for: destination.pixelFormat), angle: fallbackAngle.turned, seed: seed, layers: UInt32(layers.count),
                orientationStrength: strength)
            let draw = EffectLibrary.pass("image_hatch", textures: [destination, source, tensor], buffers: [.value(record), .array(strokes.isEmpty ? [HatchLayerRecord()] : strokes)])
            try EffectLibrary.encode(preparation + [draw], into: &graph)
        }
    }

    @MemberwiseInit(.public) public struct InkPlate: Equatable, Sendable {
        public var color: SIMD3<Float>
        public var screen: HalftoneSpot
        public var angle: Angle
        public var spacing: Float
        public var offset: SIMD2<Float> = .zero

        fileprivate func record() throws(RenderingError) -> InkPlateRecord {
            try RenderingError.require(color.isFinite && color.min() >= 0 && angle.radians.isFinite && spacing.isFinite && spacing > 0 && offset.x.isFinite && offset.y.isFinite, .parameters)
            return InkPlateRecord(color: color, offset: offset, angle: angle.turned, spacing: spacing, screen: screen)
        }
    }

    @MemberwiseInit(.public) public struct SpotInk: ComputeEffect, Equatable {
        public var plates: [InkPlate]
        public var paper: SIMD3<Float>
        public var grain: Float = 0
        public var seed: UInt32 = 0
        public var grainFrequency: Float = 0.65
        public var inkLimit: Float? = nil
        public var regularization: Float = 0.002
        public var iterations: UInt8 = 18

        public func encode(
            source: any MTLTexture, destination: any MTLTexture, context _: EffectContext, budget _: EffectBudget, session _: ComputeEffectSession, into graph: inout PassGraph
        ) throws(RenderingError) {
            try destination.requireExtent(of: [source])
            let inks = try plates.map { plate throws(RenderingError) in try plate.record() }
            let most = Float(inks.count)
            let limit = inkLimit ?? most
            try RenderingError.require(2...SpotInkRecord.plateCapacity ~= inks.count, .capacity(inks.count, limit: SpotInkRecord.plateCapacity))
            try RenderingError.require(paper.isFinite && paper.min() > 0 && [grain, grainFrequency, limit, regularization].allSatisfy(\.isFinite), .parameters)
            let record = SpotInkRecord(
                paper: paper, grain: max(0, grain), grainFrequency: max(0, grainFrequency), inkLimit: simd_clamp(limit, 0, most), regularization: max(0, regularization), seed: seed,
                count: UInt32(inks.count), iterations: UInt32(max(1, iterations)))
            try EffectLibrary.encode([EffectLibrary.pass("spot_ink", textures: [destination, source], buffers: [.value(record), .array(inks)])], into: &graph)
        }
    }

    @MemberwiseInit(.public) public struct Watercolor: ComputeEffect {
        public var paperHeight: any MTLTexture
        public var flattenRadius: Float
        public var edgeDarkening: Float
        public var bleed: Float
        public var granulation: Float
        public var bloom: Float
        public var regions: (any MTLTexture)? = nil
        public var paperRepeat: Float = 1
        public var seed: UInt32 = 0
        public var edgeRange: ClosedRange<Float> = 0.015...0.15
        public var paperAngle: Angle = .zero

        private func record() throws(RenderingError) -> WatercolorRecord {
            try RenderingError.require([flattenRadius, edgeDarkening, bleed, granulation, bloom, paperRepeat].allSatisfy(\.isFinite) && flattenRadius >= 0 && paperRepeat > 0, .parameters)
            try RenderingError.require(edgeRange.lowerBound >= 0 && edgeRange.upperBound.isFinite && edgeRange.lowerBound < edgeRange.upperBound && paperAngle.radians.isFinite, .parameters)
            switch regions?.pixelFormat {
            case .r8Uint, .r16Uint, .r32Uint, nil: ()
            case let format?: throw .unmet(.pixelFormat(format))
            }
            return WatercolorRecord(
                edgeRange: SIMD2(edgeRange.lowerBound, edgeRange.upperBound), edgeDarkening: max(0, edgeDarkening), bleed: max(0, bleed), granulation: max(0, granulation), bloom: max(0, bloom),
                scale: max(2, flattenRadius + 2 * max(0, bleed)), paperRepeat: paperRepeat, paperAngle: paperAngle.turned, seed: seed)
        }

        public func encode(
            source: any MTLTexture, destination: any MTLTexture, context _: EffectContext, budget _: EffectBudget, session: ComputeEffectSession, into graph: inout PassGraph
        ) throws(RenderingError) {
            try destination.requireExtent(of: [source, regions].compactMap(\.self))
            let record = try record()
            let (width, height) = (destination.width, destination.height)
            let (pigment, preparation): (any MTLTexture, [Pass]) =
                switch flattenRadius {
                case 0: (source, [])
                default:
                    try { () throws(RenderingError) in
                        let pigment = try session.resources(of: Self.self, for: (width, height), in: graph) { allocator throws(RenderingError) in
                            try allocator.texture(width: width, height: height, pixelFormat: .rgba16Float, label: "Finishing.WatercolorPigment")
                        }
                        return (pigment, [EffectLibrary.pass("wash_flatten", textures: [pigment, source, regions], buffers: [.value(0.5 * flattenRadius)])])
                    }()
                }
            try EffectLibrary.encode(preparation + [EffectLibrary.pass("watercolor", textures: [destination, pigment, paperHeight, regions], buffers: [.value(record)])], into: &graph)
        }
    }
}
