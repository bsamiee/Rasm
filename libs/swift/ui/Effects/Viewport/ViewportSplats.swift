public import Encoding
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

    private let keyGeneration: ViewportDispatch
    private let keySorting: ViewportDispatch
    private let drawing: any MTLRenderPipelineState
    private let format: MTLPixelFormat

    public static func prepare(using library: PipelineLibrary, format: MTLPixelFormat) async throws(DomainError<MetalPipelineReason>) -> Self {
        try await Self(
            keyGeneration: ViewportDispatch("viewport_splat_keys", using: library), keySorting: ViewportDispatch("viewport_splat_sort", using: library),
            drawing: library.renderPipeline(vertexFunction: "viewport_splat_vertex", fragmentFunction: "viewport_splat_fragment", colorPixelFormats: [format], blendModes: [.premultipliedAlpha]),
            format: format)
    }

    public func draw(
        _ splats: ViewportGeometryBuffer<ViewportGaussian>, harmonics: ViewportGeometryBuffer<SIMD4<Float>>, degree: Harmonics, camera: ViewportCamera, opaquePositions: any MTLTexture,
        supportSigma: Float, minimumPixelVariance: Float, to target: any MTLTexture, into graph: inout PassGraph, crop: Crop? = nil, load: MTLLoadAction = .load
    ) throws(DomainError<MetalPipelineReason>) {
        try validateViewportRender(
            target, inputs: [opaquePositions], device: graph.commandQueue.device, pipelineDevice: drawing.device, buffers: [splats.buffer, harmonics.buffer], format: format,
            label: "Viewport.GaussianSplats")
        let _: Void =
            switch harmonics.count / degree.coefficients >= splats.count {
            case true: ()
            case false: throw .init(subject: "Viewport.GaussianSplats", reason: .invalidPassUsage("Each Gaussian requires the complete spherical-harmonic coefficient set"))
            }
        let count = splats.count
        let minBounds = crop?.minimum ?? SIMD3(repeating: -.infinity)
        let maxBounds = crop?.maximum ?? SIMD3(repeating: .infinity)
        let extent = SIMD4(Float(target.width), Float(target.height), min(max(0.5, supportSigma), 8), max(0, minimumPixelVariance))
        let settings = camera.uniforms + [SIMD4(Float(bitPattern: UInt32(count)), Float(bitPattern: degree.rawValue), 0, 0), SIMD4(minBounds, 0), SIMD4(maxBounds, 0), extent]
        let constants = try graph.scratch.allocate(settings.span)
        let uniformBinding = BufferBinding.buffer(constants.buffer, offset: constants.offset)
        let sort = try sorted(splats, uniform: uniformBinding, into: &graph)
        let arguments = try graph.argumentTable(buffers: [uniformBinding, .buffer(splats.buffer), .buffer(sort), .buffer(harmonics.buffer)], textures: [opaquePositions])
        let usages =
            renderReads([opaquePositions], geometry: splats.buffer) + [
                PassResourceUsage(resource: sort, access: .read(stages: .vertex)), PassResourceUsage(resource: harmonics.buffer, access: .read(stages: .vertex))
            ]
        try graph.renderPass(descriptor: viewportRenderDescriptor(target, load: load), label: "Viewport.GaussianSplats", usages: usages) { scope in
            scope.setRenderPipelineState(drawing)
            scope.setArgumentTable(arguments, atStages: [.vertex, .fragment])
            scope.drawPrimitives(primitiveType: .triangleStrip, vertexStart: 0, vertexCount: 4, instanceCount: splats.count)
        }
    }

    private func sorted(_ splats: ViewportGeometryBuffer<ViewportGaussian>, uniform: BufferBinding, into graph: inout PassGraph) throws(DomainError<MetalPipelineReason>) -> any MTLBuffer {
        let stages = Int.bitWidth - max(0, splats.count - 1).leadingZeroBitCount
        let padded = 1 << stages
        let byteCount = MemoryLayout<SIMD2<UInt32>>.stride * padded
        let device = graph.commandQueue.device
        let keys = try viewportResource(byteCount <= device.maxBufferLength ? device.makeBuffer(length: byteCount, options: .storageModePrivate) : nil, label: "Viewport.Splats.DepthOrder")
        let initialGrid = MTLSize(width: padded, height: 1, depth: 1)
        let sortGrid = MTLSize(width: max(1, padded / 2), height: 1, depth: 1)
        let initialTable = try graph.argumentTable(buffers: [.buffer(keys), .buffer(splats.buffer), uniform])
        let offsets = (0..<stages).flatMap { stage in (0...stage).reversed().map { step in SIMD2(UInt32(1) << step, UInt32(2) << stage) } }
        let sortTables = try offsets.map { step throws(DomainError<MetalPipelineReason>) in
            let constants = try graph.scratch.allocate(step)
            return try graph.argumentTable(buffers: [.buffer(keys), .buffer(constants.buffer, offset: constants.offset)])
        }
        let usages = [PassResourceUsage(resource: keys, access: .write(stages: .dispatch)), PassResourceUsage(resource: splats.buffer, access: .read(stages: .dispatch))]
        try graph.computePass(label: "Viewport.Splats.Sort", usages: usages) { scope in
            scope.setComputePipelineState(keyGeneration.pipeline)
            scope.setArgumentTable(initialTable)
            scope.dispatchThreads(initialGrid, threadsPerThreadgroup: keyGeneration.threadgroup(for: initialGrid))
            scope.setComputePipelineState(keySorting.pipeline)
            sortTables.forEach { table in
                scope.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch)
                scope.setArgumentTable(table)
                scope.dispatchThreads(sortGrid, threadsPerThreadgroup: keySorting.threadgroup(for: sortGrid))
            }
        }
        return keys
    }
}
