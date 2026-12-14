internal import EffectsLayout
@unsafe @preconcurrency public import Metal
public import Rendering

// --- [MODELS] --------------------------------------------------------------------------

public struct ViewportSplats: Sendable {
    public enum Harmonics: UInt32, Sendable {
        case constant
        case linear
        case quadratic
        case cubic

        var coefficients: Int { Int((rawValue + 1) * (rawValue + 1)) }
    }

    public struct Crop: Sendable {
        public let minimum: SIMD3<Float>
        public let maximum: SIMD3<Float>

        public init(minimum: SIMD3<Float>, maximum: SIMD3<Float>) {
            self.minimum = minimum
            self.maximum = maximum
        }
    }

    private let keyGeneration: any MTLComputePipelineState
    private let blockSorting: any MTLComputePipelineState
    private let exchanges: [any MTLComputePipelineState]
    private let drawing: any MTLRenderPipelineState
    private let format: MTLPixelFormat

    public static func prepare(using library: PipelineLibrary, format: MTLPixelFormat) async throws(RenderingError) -> Self {
        try await Self(
            keyGeneration: library.computePipeline(functionName: "viewport_splat_keys", reflection: PipelineLibrary.bindingReflection),
            blockSorting: library.computePipeline(functionName: DescendingKeySort.blocks.function, reflection: PipelineLibrary.bindingReflection),
            exchanges: [
                library.computePipeline(functionName: DescendingKeySort.exchange(bits: 1).function, reflection: PipelineLibrary.bindingReflection),
                library.computePipeline(functionName: DescendingKeySort.exchange(bits: 2).function, reflection: PipelineLibrary.bindingReflection),
                library.computePipeline(functionName: DescendingKeySort.exchange(bits: 3).function, reflection: PipelineLibrary.bindingReflection),
                library.computePipeline(functionName: DescendingKeySort.exchange(bits: 4).function, reflection: PipelineLibrary.bindingReflection)
            ], drawing: library.renderPipeline(vertexFunction: "viewport_splat_vertex", fragmentFunction: "viewport_splat_fragment", colorPixelFormats: [format], blendModes: [.premultipliedAlpha]),
            format: format)
    }

    public func draw(
        _ splats: ViewportGeometryBuffer<ViewportGaussian>, harmonics: ViewportGeometryBuffer<SIMD4<Float>>, degree: Harmonics, camera: ViewportCamera, opaquePositions: any MTLTexture,
        supportSigma: Float, minimumPixelVariance: Float, to target: any MTLTexture, into graph: inout PassGraph, crop: Crop? = nil, load: MTLLoadAction = .load
    ) throws(RenderingError) {
        try validateViewportRender(target, inputs: [opaquePositions], device: graph.commandQueue.device, pipelineDevice: drawing.device, buffers: [splats.buffer, harmonics.buffer], format: format)
        try RenderingError.require(harmonics.count / degree.coefficients >= splats.count, .parameters)
        let count = splats.count
        let minBounds = crop?.minimum ?? SIMD3(repeating: -.infinity)
        let maxBounds = crop?.maximum ?? SIMD3(repeating: .infinity)
        let extent = SIMD4(Float(target.width), Float(target.height), min(max(0.5, supportSigma), 8), max(0, minimumPixelVariance))
        let settings = SplatViewRecord(camera: camera.uniforms, counts: SIMD4(UInt32(count), degree.rawValue, 0, 0), lower: SIMD4(minBounds, 0), upper: SIMD4(maxBounds, 0), extent: extent)
        let constants = try graph.scratch.allocate(settings)
        let indirect = try graph.scratch.allocate(MTLDrawPrimitivesIndirectArguments(vertexCount: 4, instanceCount: 0, vertexStart: 0, baseInstance: 0))
        let order = try sorted(splats, harmonics: harmonics, uniforms: constants, indirect: indirect, into: &graph)
        let arguments = try graph.argumentTable(buffers: [.buffer(constants.buffer, offset: constants.offset), .buffer(order.projections), .buffer(order.keys)], textures: [opaquePositions])
        let usages =
            renderReads([opaquePositions], vertexBuffers: [order.projections, order.keys, indirect.buffer]) + [
                PassResourceUsage(resource: constants.buffer, access: .read(stages: [.vertex, .fragment]))
            ]
        try graph.renderPass(descriptor: viewportRenderDescriptor(target, load: load), label: "Viewport.GaussianSplats", usages: usages) { scope throws(RenderingError) in
            scope.setRenderPipelineState(drawing)
            scope.setArgumentTable(arguments, atStages: [.vertex, .fragment])
            try scope.drawPrimitives(primitiveType: .triangleStrip, indirectBuffer: indirect.buffer, indirectOffset: indirect.offset)
        }
    }

    private static let projectionStride = 3 * MemoryLayout<SIMD4<Float>>.stride

    private func sorted(
        _ splats: ViewportGeometryBuffer<ViewportGaussian>, harmonics: ViewportGeometryBuffer<SIMD4<Float>>, uniforms: ScratchSlice, indirect: ScratchSlice, into graph: inout PassGraph
    ) throws(RenderingError) -> (keys: any MTLBuffer, projections: any MTLBuffer) {
        let padded = max(DescendingKeySort.minimumLength, 1 << (Int.bitWidth - max(0, splats.count - 1).leadingZeroBitCount))
        let device = graph.commandQueue.device
        let buffer = { (length: Int) throws(RenderingError) in
            try viewportResource(length <= device.maxBufferLength ? device.makeBuffer(length: length, options: .storageModePrivate) : nil, .buffer(bytes: length))
        }
        let keys = try buffer(MemoryLayout<SIMD2<UInt32>>.stride * padded)
        let projections = try buffer(Self.projectionStride * max(1, splats.count))
        let generate = Pass(
            pipeline: keyGeneration,
            bindings: [
                .buffer(0): .buffer(keys), .buffer(1): .buffer(splats.buffer), .buffer(2): .buffer(uniforms.buffer, offset: uniforms.offset), .buffer(3): .buffer(harmonics.buffer),
                .buffer(4): .buffer(projections), .buffer(5): .buffer(indirect.buffer, offset: indirect.offset)
            ], grid: .threads(MTLSize(width: padded, height: 1, depth: 1)))
        let passes = DescendingKeySort.passes(keys, length: padded) { kernel, buffers, grid in
            let pipeline =
                switch kernel {
                case .blocks: blockSorting
                case .exchange(let bits): exchanges[bits - 1]
                }
            return Pass(pipeline: pipeline, bindings: Dictionary(uniqueKeysWithValues: buffers.enumerated().map { index, argument in (Pass.Binding.buffer(index), argument) }), grid: grid)
        }
        try graph.encode([generate] + passes, label: "Viewport.Splats.Sort")
        return (keys, projections)
    }
}
