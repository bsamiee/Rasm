internal import EffectsLayout
internal import ImagingLayout
@unsafe @preconcurrency public import Metal
public import Rendering
public import ShadingLayout
public import SwiftUI
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

public struct FinishingStructureTensor: Equatable, Sendable {
    public let coherence: Float
    private let sigma: Float

    public init(coherence: Float = 0.5, baseSigma: Float = 0.65, coherenceScale: Float = 1.85) {
        self.coherence = coherence.isFinite ? simd_clamp(coherence, 0, 1) : 0.5
        sigma = max(Float.ulpOfOne, baseSigma) + max(0, coherenceScale) * self.coherence
    }

    fileprivate func passes(source: any MTLTexture, session: ComputeEffectSession, in graph: borrowing PassGraph) throws(RenderingError) -> (tensor: any MTLTexture, passes: [Pass]) {
        let (width, height) = (source.width, source.height)
        let fields = try session.resources(of: Self.self, for: (width, height), in: graph) { allocator throws(RenderingError) in
            (
                tensor: try allocator.texture(width: width, height: height, pixelFormat: .rgba16Float, label: "Finishing.StructureTensor"),
                smoothed: try allocator.texture(width: width, height: height, pixelFormat: .rgba16Float, label: "Finishing.TensorRows")
            )
        }
        return (
            fields.tensor,
            [
                Pass("structure_tensor", bindings: Pass.bindings([fields.tensor, source]), library: .rendering),
                Pass("structure_blur", bindings: Pass.bindings([fields.smoothed, fields.tensor], buffers: [.value(SIMD2<Float>(sigma, 0))]), library: .rendering),
                Pass("structure_blur", bindings: Pass.bindings([fields.tensor, fields.smoothed], buffers: [.value(SIMD2<Float>(0, sigma))]), library: .rendering)
            ]
        )
    }
}

public struct FinishingContours: ComputeEffect, Equatable {
    public let lineWidth: Float
    public let threshold: Float
    public let structure: FinishingStructureTensor
    public let ink: Color
    public let paper: Color
    private let softness: Float

    public init(
        sharpness: Float, threshold: Float, lineWidth: Float, ink: Color, paper: Color, structure: FinishingStructureTensor = FinishingStructureTensor(), sharpnessScale: Float = 0.035
    ) throws(RenderingError) {
        try RenderingError.require([sharpness, threshold, lineWidth, sharpnessScale].allSatisfy(\.isFinite) && sharpness > 0 && threshold >= 0 && lineWidth > 0 && sharpnessScale > 0, .parameters)
        self.lineWidth = lineWidth
        self.threshold = threshold
        self.structure = structure
        self.ink = ink
        self.paper = paper
        softness = sharpnessScale / sharpness
    }

    public func encode(
        source: any MTLTexture, destination: any MTLTexture, context: EffectContext, budget _: EffectBudget, session: ComputeEffectSession, into graph: inout PassGraph
    ) throws(RenderingError) {
        try destination.validateWrite(inputs: [source], device: graph.commandQueue.device)
        let (width, height) = (destination.width, destination.height)
        let response = try session.resources(of: Self.self, for: (width, height), in: graph) { allocator throws(RenderingError) in
            try allocator.texture(width: width, height: height, pixelFormat: .rgba16Float, label: "Finishing.ContourResponse")
        }
        let (tensor, preparation) = try structure.passes(source: source, session: session, in: graph)
        let record = Pass.Argument.value(
            CoherentLineParameters(
                ink: EffectDraw.stored(context.resolveRGBA(ink), in: context, for: destination.pixelFormat),
                paper: EffectDraw.stored(context.resolveRGBA(paper), in: context, for: destination.pixelFormat), width: simd_clamp(lineWidth, 0.25, Float(max(width, height))), threshold: threshold,
                softness: softness, coherence: structure.coherence))
        let draw = [
            Pass("line_response", bindings: Pass.bindings([response, source, tensor], buffers: [record]), library: .rendering),
            Pass("coherent_lines", bindings: Pass.bindings([destination, source, response], buffers: [record]), library: .rendering)
        ]
        try EffectLibrary.encode(preparation + draw, into: &graph)
    }
}

public struct FinishingHatchLayer: Equatable, Sendable {
    public let angle: Angle
    public let spacing: Float
    public let length: Float
    public let pressure: Float
    public let onset: Float
    public let softness: Float
    public let jitter: Float

    public init(angle: Angle, spacing: Float, length: Float, pressure: Float, onset: Float, softness: Float, jitter: Float) throws(RenderingError) {
        try RenderingError.require(
            angle.radians.isFinite && [spacing, length, pressure, softness].allSatisfy { value in value.isFinite && value > 0 } && onset.isFinite && jitter.isFinite, .parameters)
        self.angle = angle
        self.spacing = max(1, spacing)
        self.length = length
        self.pressure = pressure
        self.onset = simd_clamp(onset, 0, 1)
        self.softness = softness
        self.jitter = simd_clamp(jitter, 0, 1)
    }

    fileprivate var record: HatchLayerRecord { HatchLayerRecord(angle: angle.turned, spacing: spacing, length: length, pressure: pressure, onset: onset, softness: softness, jitter: jitter) }
}

public struct FinishingHatching: ComputeEffect, Equatable {
    public let layers: [FinishingHatchLayer]
    public let fallbackAngle: Angle
    public let structure: FinishingStructureTensor
    public let ink: Color
    public let paper: Color
    public let seed: UInt32
    public let orientationStrength: Float

    public init(
        layers: [FinishingHatchLayer], fallbackAngle: Angle, ink: Color, paper: Color, structure: FinishingStructureTensor = FinishingStructureTensor(), seed: UInt32 = 0,
        orientationStrength: Float = 1
    ) {
        self.layers = layers
        self.fallbackAngle = fallbackAngle
        self.structure = structure
        self.ink = ink
        self.paper = paper
        self.seed = seed
        self.orientationStrength = orientationStrength.isFinite ? simd_clamp(orientationStrength, 0, 1) : 1
    }

    public func encode(
        source: any MTLTexture, destination: any MTLTexture, context: EffectContext, budget _: EffectBudget, session: ComputeEffectSession, into graph: inout PassGraph
    ) throws(RenderingError) {
        try destination.validateWrite(inputs: [source], device: graph.commandQueue.device)
        let (tensor, preparation): ((any MTLTexture)?, [Pass]) =
            switch orientationStrength > 0 && !layers.isEmpty {
            case true: try structure.passes(source: source, session: session, in: graph)
            case false: (nil, [])
            }
        let record = ImageHatchRecord(
            ink: EffectDraw.stored(context.resolveRGBA(ink), in: context, for: destination.pixelFormat),
            paper: EffectDraw.stored(context.resolveRGBA(paper), in: context, for: destination.pixelFormat), angle: fallbackAngle.turned, seed: seed, layers: UInt32(layers.count),
            orientationStrength: orientationStrength)
        let draw = EffectLibrary.pass("image_hatch", textures: [destination, source, tensor], buffers: [.value(record), .array(layers.isEmpty ? [HatchLayerRecord()] : layers.map(\.record))])
        try EffectLibrary.encode(preparation + [draw], into: &graph)
    }
}

public struct FinishingInkPlate: Equatable, Sendable {
    public let color: SIMD3<Float>
    public let screen: HalftoneSpot
    public let angle: Angle
    public let spacing: Float
    public let offset: SIMD2<Float>

    public init(color: SIMD3<Float>, screen: HalftoneSpot, angle: Angle, spacing: Float, offset: SIMD2<Float> = .zero) throws(RenderingError) {
        try RenderingError.require(color.isFinite && color.min() >= 0 && angle.radians.isFinite && spacing.isFinite && spacing > 0 && offset.x.isFinite && offset.y.isFinite, .parameters)
        self.color = color
        self.screen = screen
        self.angle = angle
        self.spacing = spacing
        self.offset = offset
    }

    fileprivate var record: InkPlateRecord { InkPlateRecord(color: color, offset: offset, angle: angle.turned, spacing: spacing, screen: screen) }
}

public struct FinishingSpotInk: ComputeEffect, Equatable {
    public let plates: [FinishingInkPlate]
    public let paper: SIMD3<Float>
    public let grain: Float
    public let grainFrequency: Float
    public let inkLimit: Float
    public let regularization: Float
    public let iterations: UInt8
    public let seed: UInt32

    public init(
        plates: [FinishingInkPlate], paper: SIMD3<Float>, grain: Float = 0, seed: UInt32 = 0, grainFrequency: Float = 0.65, inkLimit: Float? = nil, regularization: Float = 0.002,
        iterations: UInt8 = 18
    ) throws(RenderingError) {
        try RenderingError.require(2...SpotInkRecord.plateCapacity ~= plates.count, .capacity(plates.count, limit: SpotInkRecord.plateCapacity))
        let maximum = Float(plates.count)
        let limit = inkLimit ?? maximum
        try RenderingError.require(paper.isFinite && paper.min() > 0 && [grain, grainFrequency, limit, regularization].allSatisfy(\.isFinite), .parameters)
        self.plates = plates
        self.paper = paper
        self.grain = max(0, grain)
        self.grainFrequency = max(0, grainFrequency)
        self.inkLimit = min(maximum, max(0, limit))
        self.regularization = max(0, regularization)
        self.iterations = max(1, iterations)
        self.seed = seed
    }

    public func encode(
        source: any MTLTexture, destination: any MTLTexture, context _: EffectContext, budget _: EffectBudget, session _: ComputeEffectSession, into graph: inout PassGraph
    ) throws(RenderingError) {
        try destination.validateWrite(inputs: [source], device: graph.commandQueue.device)
        let record = SpotInkRecord(
            paper: paper, grain: grain, grainFrequency: grainFrequency, inkLimit: inkLimit, regularization: regularization, seed: seed, count: UInt32(plates.count), iterations: UInt32(iterations))
        try EffectLibrary.encode([EffectLibrary.pass("spot_ink", textures: [destination, source], buffers: [.value(record), .array(plates.map(\.record))])], into: &graph)
    }
}

public struct FinishingWatercolor: ComputeEffect {
    public let paperHeight: any MTLTexture
    public let regions: (any MTLTexture)?
    public let flattenRadius: Float
    private let record: WatercolorRecord

    public init(
        paperHeight: any MTLTexture, flattenRadius: Float, edgeDarkening: Float, bleed: Float, granulation: Float, bloom: Float, regions: (any MTLTexture)? = nil, paperRepeat: Float = 1,
        seed: UInt32 = 0, edgeRange: ClosedRange<Float> = 0.015...0.15, paperAngle: Angle = .zero
    ) throws(RenderingError) {
        try RenderingError.require([flattenRadius, edgeDarkening, bleed, granulation, bloom, paperRepeat].allSatisfy(\.isFinite) && flattenRadius >= 0 && paperRepeat > 0, .parameters)
        try RenderingError.require(edgeRange.lowerBound >= 0 && edgeRange.upperBound.isFinite && edgeRange.lowerBound < edgeRange.upperBound && paperAngle.radians.isFinite, .parameters)
        switch regions?.pixelFormat {
        case .r8Uint, .r16Uint, .r32Uint, nil: ()
        case let format?: throw .init(.unmet(.pixelFormat(format)))
        }
        self.paperHeight = paperHeight
        self.regions = regions
        self.flattenRadius = flattenRadius
        record = WatercolorRecord(
            edgeRange: SIMD2(edgeRange.lowerBound, edgeRange.upperBound), edgeDarkening: max(0, edgeDarkening), bleed: max(0, bleed), granulation: max(0, granulation), bloom: max(0, bloom),
            scale: max(2, flattenRadius + 2 * max(0, bleed)), paperRepeat: paperRepeat, paperAngle: paperAngle.turned, seed: seed)
    }

    public func encode(
        source: any MTLTexture, destination: any MTLTexture, context _: EffectContext, budget _: EffectBudget, session: ComputeEffectSession, into graph: inout PassGraph
    ) throws(RenderingError) {
        try destination.validateWrite(inputs: [source, regions].compactMap(\.self), device: graph.commandQueue.device)
        try destination.validateWrite(inputs: [paperHeight], device: graph.commandQueue.device, matchingSize: false)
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
