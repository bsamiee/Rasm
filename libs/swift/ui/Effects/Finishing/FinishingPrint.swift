@unsafe @preconcurrency public import Metal
public import Rendering
public import SwiftUI
internal import simd

// --- [OPERATIONS] ----------------------------------------------------------------------

extension FinishingPass {
    // --- [INK]

    public static func inkContours(
        source: any MTLTexture, sharpness: Float, threshold: Float, lineWidth: Float, coherence: Float, ink: Color, paper: Color, to output: any MTLTexture, into graph: inout PassGraph,
        context: EffectContext = .idle, configuration: Configuration = .standard
    ) throws(RenderingError) {
        try validate(output: output, source: [source], in: graph)
        try RenderingError.require([sharpness, threshold, lineWidth, coherence].allSatisfy(\.isFinite) && sharpness > 0 && threshold >= 0 && lineWidth > 0, .parameters)
        let width = simd_clamp(lineWidth, 0.25, Float(max(output.width, output.height)))
        let allocator = ComputeEffectSession(device: output.device)
        let dog = try allocator.makeTexture(width: output.width, height: output.height, pixelFormat: .rgba32Float, label: "Finishing.ContourResponse")
        let (tensor, tensorStages) = try structureTensor(source: source, coherence: coherence, configuration: configuration)
        let settings = Pass.Argument.array([
            SIMD4(width, threshold, configuration.contourSharpnessScale / sharpness, simd_clamp(coherence, 0, 1)), premultiplied(ink, context), premultiplied(paper, context)
        ])
        let draw = [
            EffectLibrary.pass("finishing_ink_dog", textures: [dog, source, tensor], buffers: [settings]),
            EffectLibrary.pass("finishing_ink_contours", textures: [output, source, dog], buffers: [settings])
        ]
        try EffectLibrary.encode(tensorStages + draw, into: &graph)
    }

    public static func imageHatch(
        source: any MTLTexture, layers: [FinishingHatchLayer], fallbackAngle: Angle, coherence: Float, ink: Color, paper: Color, to output: any MTLTexture, into graph: inout PassGraph,
        seed: UInt32 = 0, context: EffectContext = .idle, configuration: Configuration = .standard
    ) throws(RenderingError) {
        try validate(output: output, source: [source], in: graph)
        try RenderingError.require(layers.allSatisfy(\.isValid) && layers.count <= configuration.maximumHatchLayers && fallbackAngle.radians.isFinite && coherence.isFinite, .parameters)
        let (tensor, preparation) = try structureTensor(source: source, coherence: coherence, configuration: configuration)
        let base = Float(fallbackAngle.radians.truncatingRemainder(dividingBy: 2 * Double.pi))
        let layerSettings = layers.flatMap { layer in
            [
                SIMD4<Float>(Float(layer.angle.radians.truncatingRemainder(dividingBy: 2 * Double.pi)), max(1, layer.spacing), simd_clamp(layer.onset, 0, 1), layer.length),
                SIMD4<Float>(max(Float.ulpOfOne, layer.softness), simd_clamp(layer.jitter, 0, 1), layer.pressure, 0)
            ]
        }
        let settings = [SIMD4(base, Float(bitPattern: seed), Float(layers.count), 0), premultiplied(ink, context), premultiplied(paper, context), .zero] + layerSettings
        let draw = EffectLibrary.pass("finishing_image_hatch", textures: [output, source, tensor], buffers: [.array(settings)])
        try EffectLibrary.encode(preparation + [draw], into: &graph)
    }

    public static func spotInk(
        source: any MTLTexture, inks: [FinishingInkPlate], paper: SIMD3<Float>, to output: any MTLTexture, into graph: inout PassGraph, grain: Float = 0, seed: UInt32 = 0
    ) throws(RenderingError) {
        try validate(output: output, source: [source], in: graph)
        try RenderingError.require((2...4).contains(inks.count) && inks.allSatisfy(\.isValid) && (0..<3).allSatisfy { paper[$0] > 0 && paper[$0].isFinite } && grain.isFinite, .parameters)
        let plates = inks.flatMap { plate in
            [SIMD4(plate.color, Float(plate.screen.rawValue)), SIMD4(Float(plate.angle.radians.truncatingRemainder(dividingBy: 2 * Double.pi)), plate.spacing, plate.offset.x, plate.offset.y)]
        }
        let settings = [SIMD4(paper, 0), SIMD4(Float(inks.count), max(0, grain), Float(bitPattern: seed), 0)] + plates + Array(repeating: SIMD4<Float>.zero, count: 2 * (4 - inks.count))
        try EffectLibrary.encode([EffectLibrary.pass("finishing_spot_ink", textures: [output, source], buffers: [.array(settings)])], into: &graph)
    }

    // --- [WATERCOLOR]

    public static func watercolorWash(
        source: any MTLTexture, paperHeight: any MTLTexture, flattenRadius: Float, edgeDarkening: Float, bleed: Float, granulation: Float, bloom: Float, to output: any MTLTexture,
        into graph: inout PassGraph, regions: (any MTLTexture)? = nil, paperRepeat: Float = 1, seed: UInt32 = 0
    ) throws(RenderingError) {
        let regionInputs = [regions].compactMap(\.self)
        try validate(output: output, source: [source] + regionInputs, in: graph)
        try validate(output: output, source: [paperHeight], in: graph, matchingSize: false)
        switch regionInputs.first(where: { image in ![.r8Uint, .r16Uint, .r32Uint].contains(image.pixelFormat) }) {
        case let invalid?: throw .init(.unmet(.pixelFormat(invalid.pixelFormat)))
        case nil: ()
        }
        try RenderingError.require([flattenRadius, edgeDarkening, bleed, granulation, bloom, paperRepeat].allSatisfy(\.isFinite) && flattenRadius >= 0 && paperRepeat > 0, .parameters)
        let allocator = ComputeEffectSession(device: output.device)
        let pigment = try allocator.makeTexture(width: output.width, height: output.height, pixelFormat: .rgba16Float, label: "Finishing.WatercolorPigment")
        let values = [SIMD4(max(0, edgeDarkening), max(0, bleed), max(0, granulation), max(0, bloom)), SIMD4(max(2, flattenRadius + 2 * max(0, bleed)), Float(bitPattern: seed), paperRepeat, 0)]
        let stages = [
            EffectLibrary.pass(regions == nil ? "finishing_wash_flatten" : "finishing_wash_flatten_regions", textures: [pigment, source] + regionInputs, buffers: [.value(0.5 * flattenRadius)]),
            EffectLibrary.pass(regions == nil ? "finishing_watercolor" : "finishing_watercolor_regions", textures: [output, pigment, paperHeight] + regionInputs, buffers: [.array(values)])
        ]
        try EffectLibrary.encode(stages, into: &graph)
    }

    // --- [STRUCTURE_TENSOR]

    private static func structureTensor(source: any MTLTexture, coherence: Float, configuration: Configuration) throws(RenderingError) -> (any MTLTexture, [Pass]) {
        let allocator = ComputeEffectSession(device: source.device)
        let first = try allocator.makeTexture(width: source.width, height: source.height, pixelFormat: .rgba32Float, label: "Finishing.StructureTensor")
        let second = try allocator.makeTexture(width: source.width, height: source.height, pixelFormat: .rgba32Float, label: "Finishing.TensorHorizontal")
        let sigma = configuration.structureTensorBaseSigma + configuration.structureTensorCoherenceScale * simd_clamp(coherence, 0, 1)
        return (
            first,
            [
                EffectLibrary.pass("finishing_ink_tensor", textures: [first, source]),
                EffectLibrary.pass("finishing_ink_tensor_blur", textures: [second, first], buffers: [.value(SIMD4<Float>(sigma, 0, 0, 0))]),
                EffectLibrary.pass("finishing_ink_tensor_blur", textures: [first, second], buffers: [.value(SIMD4<Float>(sigma, 1, 0, 0))])
            ]
        )
    }
}
