internal import Concurrency
internal import EffectsLayout
@unsafe @preconcurrency public import Metal
public import Rendering

// --- [TYPES] ---------------------------------------------------------------------------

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
    private let drawing: any MTLRenderPipelineState
    private let depthTest: any MTLDepthStencilState
    private let format: MTLPixelFormat

    public static func prepare(using library: PipelineLibrary, format: MTLPixelFormat) async throws(RenderingError) -> Self {
        try await ImageSorting.prepare(on: library.device)
        return try await Self(
            keyGeneration: library.computePipeline(functionName: "viewport_splat_keys", reflection: PipelineLibrary.bindingReflection),
            drawing: library.renderPipeline(vertexFunction: "viewport_splat_vertex", fragmentFunction: "viewport_splat_fragment", colorPixelFormats: [format], blendModes: [.premultipliedAlpha]),
            depthTest: viewportDepthState(on: library.device), format: format)
    }

    public func draw(
        _ splats: ViewportGeometryBuffer<ViewportGaussian>, harmonics: ViewportGeometryBuffer<ViewportGaussian.Harmonic>, degree: Harmonics, camera: ViewportCamera, depth: any MTLTexture,
        supportSigma: Float, minimumPixelVariance: Float, session: ComputeEffectSession, to target: any MTLTexture, into graph: inout PassGraph, crop: Crop? = nil, load: MTLLoadAction = .load
    ) throws(RenderingError) {
        try validateViewportRender(target, inputs: [depth], device: graph.commandQueue.device, pipelineDevice: drawing.device, buffers: [splats.buffer, harmonics.buffer], format: format)
        try RenderingError.require(harmonics.count / degree.coefficients >= splats.count, .parameters)
        let count = splats.count
        let minBounds = crop?.minimum ?? SIMD3(repeating: -.infinity)
        let maxBounds = crop?.maximum ?? SIMD3(repeating: .infinity)
        let support = min(max(Float.ulpOfOne.squareRoot(), supportSigma), 8)
        let settings = SplatViewRecord(
            camera: camera.uniforms, lower: minBounds, upper: maxBounds, extent: SIMD2(Float(target.width), Float(target.height)), support: support, variance: max(0, minimumPixelVariance),
            count: UInt32(count), degree: degree.rawValue)
        let constants = try graph.scratch.allocate(settings)
        let indirect = try graph.scratch.allocate(MTLDrawPrimitivesIndirectArguments(vertexCount: 4, instanceCount: 0, vertexStart: 0, baseInstance: 0))
        let order = try sorted(splats, harmonics: harmonics, uniforms: constants, indirect: indirect, session: session, into: &graph)
        let arguments = try graph.argumentTable(buffers: [.buffer(constants.buffer, offset: constants.offset), .buffer(order.projections), .buffer(order.keys)])
        let usages =
            renderReads([], vertexBuffers: [order.projections, order.keys, indirect.buffer]) + [
                PassResourceUsage(resource: constants.buffer, access: .read(stages: [.vertex, .fragment]))
            ]
        try graph.renderPass(descriptor: viewportPass(to: target, load: load, behind: depth), label: "Viewport.GaussianSplats", usages: usages) { scope throws(RenderingError) in
            scope.setDepthStencilState(depthTest)
            scope.setRenderPipelineState(drawing)
            scope.setArgumentTable(arguments, atStages: [.vertex, .fragment])
            try scope.drawPrimitives(primitiveType: .triangleStrip, indirectBuffer: indirect.buffer, indirectOffset: indirect.offset)
        }
    }

    private func sorted(
        _ splats: ViewportGeometryBuffer<ViewportGaussian>, harmonics: ViewportGeometryBuffer<ViewportGaussian.Harmonic>, uniforms: ScratchSlice, indirect: ScratchSlice, session: ComputeEffectSession,
        into graph: inout PassGraph
    ) throws(RenderingError) -> (keys: any MTLBuffer, projections: any MTLBuffer) {
        let count = max(1, splats.count)
        let (keys, projections) = try session.resources(of: Self.self, for: count, in: graph) { allocator throws(RenderingError) in
            (
                try allocator.buffer(of: SIMD2<UInt32>.self, count: count, label: "Splats.Keys"),
                try allocator.buffer(of: SIMD4<Float>.self, count: 3 * count, label: "Splats.Projections")
            )
        }
        let generate = Pass(
            pipeline: keyGeneration,
            bindings: Pass.bindings(buffers: [
                .buffer(keys), .buffer(splats.buffer), .buffer(uniforms.buffer, offset: uniforms.offset), .buffer(harmonics.buffer), .buffer(projections),
                .buffer(indirect.buffer, offset: indirect.offset)
            ]), grid: .threads(MTLSize(width: count, height: 1, depth: 1)))
        try graph.encode([generate] + ImageSorting.pairs(in: keys, count: count, descending: true), label: "Viewport.Splats.Sort")
        return (keys, projections)
    }
}
