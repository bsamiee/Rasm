internal import simd
public import Encoding
@unsafe @preconcurrency public import Metal
public import Rendering
public import SwiftUI

// --- [OPERATIONS] ----------------------------------------------------------------------

extension FinishingPass {
    // --- [INK]

    public static func inkContours(
        source: any MTLTexture, sharpness: Float, threshold: Float, lineWidth: Float, coherence: Float, ink: Color, paper: Color, to output: any MTLTexture, into graph: inout PassGraph,
        context: EffectContext = .idle
    ) throws(DomainError<MetalPipelineReason>) {
        try validate(output: output, source: [source], in: graph)
        try require([sharpness, threshold, lineWidth, coherence].allSatisfy(\.isFinite) && sharpness > 0 && threshold >= 0 && lineWidth > 0, "Ink contours")
        let width = simd_clamp(lineWidth, 0.25, Float(max(output.width, output.height)))
        let allocator = ComputeEffectSession(device: output.device)
        let dog = try allocator.makeTexture(width: output.width, height: output.height, pixelFormat: .rgba32Float, label: "Finishing.ContourResponse")
        let (tensor, tensorStages) = try structureTensor(source: source, coherence: coherence, into: &graph)
        let settings = [SIMD4(width, threshold, 0.035 / sharpness, simd_clamp(coherence, 0, 1)), premultiplied(ink, context), premultiplied(paper, context)]
        let inkSettings = try graph.scratch.allocate(settings.span).gpuAddress
        let draw = [
            ProceduralDispatch("finishing_ink_dog", output: dog, inputs: [source, tensor], buffers: [.address(inkSettings)]),
            ProceduralDispatch("finishing_ink_contours", output: output, inputs: [source, dog], buffers: [.address(inkSettings)])
        ]
        try ProceduralDispatch.encode(tensorStages + draw, into: &graph)
    }

    public static func imageHatch(
        source: any MTLTexture, layers: [FinishingHatchLayer], fallbackAngle: Angle, coherence: Float, ink: Color, paper: Color, to output: any MTLTexture, into graph: inout PassGraph,
        seed: UInt32 = 0, context: EffectContext = .idle
    ) throws(DomainError<MetalPipelineReason>) {
        try validate(output: output, source: [source], in: graph)
        try require(layers.allSatisfy(\.isValid) && layers.count <= 64 && fallbackAngle.radians.isFinite && coherence.isFinite, "Image hatching")
        let (tensor, preparation) = try structureTensor(source: source, coherence: coherence, into: &graph)
        let base = Float(fallbackAngle.radians.truncatingRemainder(dividingBy: 2 * Double.pi))
        let layerSettings = layers.flatMap { layer in
            [
                SIMD4<Float>(Float(layer.angle.radians.truncatingRemainder(dividingBy: 2 * Double.pi)), max(1, layer.spacing), simd_clamp(layer.onset, 0, 1), layer.length),
                SIMD4<Float>(max(Float.ulpOfOne, layer.softness), simd_clamp(layer.jitter, 0, 1), layer.pressure, 0)
            ]
        }
        let settings = [SIMD4(base, Float(bitPattern: seed), Float(layers.count), 0), premultiplied(ink, context), premultiplied(paper, context), .zero] + layerSettings
        let options = try graph.scratch.allocate(settings.span).gpuAddress
        let draw = ProceduralDispatch("finishing_image_hatch", output: output, inputs: [source, tensor], buffers: [.address(options)])
        try ProceduralDispatch.encode(preparation + [draw], into: &graph)
    }

    public static func spotInk(
        source: any MTLTexture, inks: [FinishingInkPlate], paper: SIMD3<Float>, to output: any MTLTexture, into graph: inout PassGraph, grain: Float = 0, seed: UInt32 = 0
    ) throws(DomainError<MetalPipelineReason>) {
        try require((2...4).contains(inks.count) && inks.allSatisfy(\.isValid) && (0..<3).allSatisfy { paper[$0] > 0 && paper[$0].isFinite } && grain.isFinite, "Spot ink")
        let plates = inks.flatMap { plate in
            [SIMD4(plate.color, Float(plate.screen.rawValue)), SIMD4(Float(plate.angle.radians.truncatingRemainder(dividingBy: 2 * Double.pi)), plate.spacing, plate.offset.x, plate.offset.y)]
        }
        let settings = [SIMD4(paper, 0), SIMD4(Float(inks.count), max(0, grain), Float(bitPattern: seed), 0)] + plates + Array(repeating: SIMD4<Float>.zero, count: 2 * (4 - inks.count))
        try encode("finishing_spot_ink", to: output, from: [source], uniforms: settings, into: &graph)
    }

    // --- [WATERCOLOR]

    public static func watercolorWash(
        source: any MTLTexture, paperHeight: any MTLTexture, flattenRadius: Float, edgeDarkening: Float, bleed: Float, granulation: Float, bloom: Float, to output: any MTLTexture,
        into graph: inout PassGraph, regions: (any MTLTexture)? = nil, paperRepeat: Float = 1, seed: UInt32 = 0
    ) throws(DomainError<MetalPipelineReason>) {
        let regionInputs = [regions].compactMap(\.self)
        try validate(output: output, source: [source] + regionInputs, in: graph)
        try validate(output: output, source: [paperHeight], in: graph, matchingSize: false)
        try require(
            [flattenRadius, edgeDarkening, bleed, granulation, bloom, paperRepeat].allSatisfy(\.isFinite) && flattenRadius >= 0 && paperRepeat > 0
                && (regions.map { image in [.r8Uint, .r16Uint, .r32Uint].contains(image.pixelFormat) } ?? true), "Watercolor wash")
        let allocator = ComputeEffectSession(device: output.device)
        let pigment = try allocator.makeTexture(width: output.width, height: output.height, pixelFormat: .rgba16Float, label: "Finishing.WatercolorPigment")
        let spacing = try graph.scratch.allocate(0.5 * flattenRadius).gpuAddress
        let values = [SIMD4(max(0, edgeDarkening), max(0, bleed), max(0, granulation), max(0, bloom)), SIMD4(max(2, flattenRadius + 2 * max(0, bleed)), Float(bitPattern: seed), paperRepeat, 0)]
        let settings = try graph.scratch.allocate(values.span).gpuAddress
        let stages = [
            ProceduralDispatch(regions == nil ? "finishing_wash_flatten" : "finishing_wash_flatten_regions", output: pigment, inputs: [source] + regionInputs, buffers: [.address(spacing)]),
            ProceduralDispatch(regions == nil ? "finishing_watercolor" : "finishing_watercolor_regions", output: output, inputs: [pigment, paperHeight] + regionInputs, buffers: [.address(settings)])
        ]
        try ProceduralDispatch.encode(stages, into: &graph)
    }

    // --- [STRUCTURE_TENSOR]

    private static func structureTensor(source: any MTLTexture, coherence: Float, into graph: inout PassGraph) throws(DomainError<MetalPipelineReason>) -> (any MTLTexture, [ProceduralDispatch]) {
        let allocator = ComputeEffectSession(device: source.device)
        let first = try allocator.makeTexture(width: source.width, height: source.height, pixelFormat: .rgba32Float, label: "Finishing.StructureTensor")
        let second = try allocator.makeTexture(width: source.width, height: source.height, pixelFormat: .rgba32Float, label: "Finishing.TensorHorizontal")
        let sigma = 0.65 + 1.85 * simd_clamp(coherence, 0, 1)
        let x = try graph.scratch.allocate(SIMD4<Float>(sigma, 0, 0, 0)).gpuAddress
        let y = try graph.scratch.allocate(SIMD4<Float>(sigma, 1, 0, 0)).gpuAddress
        return (
            first,
            [
                ProceduralDispatch("finishing_ink_tensor", output: first, inputs: [source]), ProceduralDispatch("finishing_ink_tensor_blur", output: second, inputs: [first], buffers: [.address(x)]),
                ProceduralDispatch("finishing_ink_tensor_blur", output: first, inputs: [second], buffers: [.address(y)])
            ]
        )
    }
}
