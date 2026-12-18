internal import EffectsLayout
@unsafe @preconcurrency public import Metal
public import Rendering
public import ShadingLayout
public import SwiftUI
internal import simd

// --- [MODELS] --------------------------------------------------------------------------

public struct FinishingStructureTensor: Equatable, Sendable {
    private struct Fields: Sendable {
        let tensor: any MTLTexture
        let smoothed: any MTLTexture
    }

    public let coherence: Float
    private let sigma: Float

    public init(coherence: Float = 0.5, baseSigma: Float = 0.65, coherenceScale: Float = 1.85) {
        self.coherence = coherence.isFinite ? simd_clamp(coherence, 0, 1) : 0.5
        sigma = max(Float.ulpOfOne, baseSigma) + max(0, coherenceScale) * self.coherence
    }

    fileprivate func passes(source: any MTLTexture, session: ComputeEffectSession, in graph: borrowing PassGraph) throws(RenderingError) -> (tensor: any MTLTexture, passes: [Pass]) {
        let (width, height) = (source.width, source.height)
        let fields = try session.resources(of: Self.self, for: (width, height), in: graph) { allocator throws(RenderingError) in
            Fields(
                tensor: try allocator.texture(width: width, height: height, pixelFormat: .rgba16Float, label: "Finishing.StructureTensor"),
                smoothed: try allocator.texture(width: width, height: height, pixelFormat: .rgba16Float, label: "Finishing.TensorRows"))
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

// --- [COMPOSITION] ---------------------------------------------------------------------

// --- [INK]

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
            InkContoursRecord(
                ink: EffectDraw.stored(context.resolveRGBA(ink), in: context, for: destination.pixelFormat),
                paper: EffectDraw.stored(context.resolveRGBA(paper), in: context, for: destination.pixelFormat), width: simd_clamp(lineWidth, 0.25, Float(max(width, height))), threshold: threshold,
                softness: softness, coherence: structure.coherence))
        let draw = [
            EffectLibrary.pass("ink_response", textures: [response, source, tensor], buffers: [record]),
            EffectLibrary.pass("ink_contours", textures: [destination, source, response], buffers: [record])
        ]
        try EffectLibrary.encode(preparation + draw, into: &graph)
    }
}

public struct FinishingHatching: ComputeEffect, Equatable {
    public let layers: [FinishingHatchLayer]
    public let fallbackAngle: Angle
    public let structure: FinishingStructureTensor
    public let ink: Color
    public let paper: Color
    public let seed: UInt32

    public init(layers: [FinishingHatchLayer], fallbackAngle: Angle, ink: Color, paper: Color, structure: FinishingStructureTensor = FinishingStructureTensor(), seed: UInt32 = 0) {
        self.layers = layers
        self.fallbackAngle = fallbackAngle
        self.structure = structure
        self.ink = ink
        self.paper = paper
        self.seed = seed
    }

    public func encode(
        source: any MTLTexture, destination: any MTLTexture, context: EffectContext, budget _: EffectBudget, session: ComputeEffectSession, into graph: inout PassGraph
    ) throws(RenderingError) {
        try destination.validateWrite(inputs: [source], device: graph.commandQueue.device)
        let (tensor, preparation) = try structure.passes(source: source, session: session, in: graph)
        let record = ImageHatchRecord(
            ink: EffectDraw.stored(context.resolveRGBA(ink), in: context, for: destination.pixelFormat),
            paper: EffectDraw.stored(context.resolveRGBA(paper), in: context, for: destination.pixelFormat), angle: fallbackAngle.turned, seed: seed, layers: UInt32(layers.count))
        let draw = EffectLibrary.pass("image_hatch", textures: [destination, source, tensor], buffers: [.value(record), .array(layers.isEmpty ? [HatchLayerRecord()] : layers.map(\.record))])
        try EffectLibrary.encode(preparation + [draw], into: &graph)
    }
}

public struct FinishingSpotInk: ComputeEffect, Equatable {
    public let plates: [FinishingInkPlate]
    public let paper: SIMD3<Float>
    public let grain: Float
    public let seed: UInt32

    public init(plates: [FinishingInkPlate], paper: SIMD3<Float>, grain: Float = 0, seed: UInt32 = 0) throws(RenderingError) {
        try RenderingError.require(2...Int(shader_ink_plate_capacity) ~= plates.count, .capacity(plates.count, limit: Int(shader_ink_plate_capacity)))
        try RenderingError.require(paper.isFinite && paper.min() > 0 && grain.isFinite, .parameters)
        self.plates = plates
        self.paper = paper
        self.grain = max(0, grain)
        self.seed = seed
    }

    public func encode(
        source: any MTLTexture, destination: any MTLTexture, context _: EffectContext, budget _: EffectBudget, session _: ComputeEffectSession, into graph: inout PassGraph
    ) throws(RenderingError) {
        try destination.validateWrite(inputs: [source], device: graph.commandQueue.device)
        let plate: (Int) -> InkPlateRecord = { index in plates.indices.contains(index) ? plates[index].record : InkPlateRecord() }
        let record = SpotInkRecord(plates: (plate(0), plate(1), plate(2), plate(3)), paper: paper, grain: grain, seed: seed, count: UInt32(plates.count))
        try EffectLibrary.encode([EffectLibrary.pass("spot_ink", textures: [destination, source], buffers: [.value(record)])], into: &graph)
    }
}

// --- [WATERCOLOR]

public struct FinishingWatercolor: ComputeEffect {
    public let paperHeight: any MTLTexture
    public let regions: (any MTLTexture)?
    public let flattenRadius: Float
    private let record: WatercolorRecord

    public init(
        paperHeight: any MTLTexture, flattenRadius: Float, edgeDarkening: Float, bleed: Float, granulation: Float, bloom: Float, regions: (any MTLTexture)? = nil, paperRepeat: Float = 1,
        seed: UInt32 = 0
    ) throws(RenderingError) {
        try RenderingError.require([flattenRadius, edgeDarkening, bleed, granulation, bloom, paperRepeat].allSatisfy(\.isFinite) && flattenRadius >= 0 && paperRepeat > 0, .parameters)
        switch regions?.pixelFormat {
        case .r8Uint, .r16Uint, .r32Uint, nil: ()
        case let format?: throw .init(.unmet(.pixelFormat(format)))
        }
        self.paperHeight = paperHeight
        self.regions = regions
        self.flattenRadius = flattenRadius
        record = WatercolorRecord(
            edgeDarkening: max(0, edgeDarkening), bleed: max(0, bleed), granulation: max(0, granulation), bloom: max(0, bloom), scale: max(2, flattenRadius + 2 * max(0, bleed)),
            paperRepeat: paperRepeat, seed: seed)
    }

    public func encode(
        source: any MTLTexture, destination: any MTLTexture, context _: EffectContext, budget _: EffectBudget, session: ComputeEffectSession, into graph: inout PassGraph
    ) throws(RenderingError) {
        try destination.validateWrite(inputs: [source, regions].compactMap(\.self), device: graph.commandQueue.device)
        try destination.validateWrite(inputs: [paperHeight], device: graph.commandQueue.device, matchingSize: false)
        let (width, height) = (destination.width, destination.height)
        let pigment = try session.resources(of: Self.self, for: (width, height), in: graph) { allocator throws(RenderingError) in
            try allocator.texture(width: width, height: height, pixelFormat: .rgba16Float, label: "Finishing.WatercolorPigment")
        }
        try EffectLibrary.encode(
            [
                EffectLibrary.pass("wash_flatten", textures: [pigment, source, regions], buffers: [.value(0.5 * flattenRadius)]),
                EffectLibrary.pass("watercolor", textures: [destination, pigment, paperHeight, regions], buffers: [.value(record)])
            ], into: &graph)
    }
}
