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
        try await Self(
            keyGeneration: library.computePipeline(functionName: "viewport_splat_keys", reflection: PipelineLibrary.bindingReflection),
            drawing: library.renderPipeline(vertexFunction: "viewport_splat_vertex", fragmentFunction: "viewport_splat_fragment", colorPixelFormats: [format], blendModes: [.premultipliedAlpha]),
            depthTest: viewportDepthState(on: library.device), format: format)
    }

    public func draw(
        _ splats: ViewportGeometryBuffer<ViewportGaussian>, harmonics: ViewportGeometryBuffer<SIMD4<Float>>, degree: Harmonics, camera: ViewportCamera, depth: any MTLTexture,
        supportSigma: Float, minimumPixelVariance: Float, to target: any MTLTexture, into graph: inout PassGraph, crop: Crop? = nil, load: MTLLoadAction = .load
    ) throws(RenderingError) {
        try validateViewportRender(target, inputs: [depth], device: graph.commandQueue.device, pipelineDevice: drawing.device, buffers: [splats.buffer, harmonics.buffer], format: format)
        try RenderingError.require(harmonics.count / degree.coefficients >= splats.count, .parameters)
        let count = splats.count
        let minBounds = crop?.minimum ?? SIMD3(repeating: -.infinity)
        let maxBounds = crop?.maximum ?? SIMD3(repeating: .infinity)
        let support = min(max(Float.ulpOfOne.squareRoot(), supportSigma), 8)
        let extent = SIMD4(Float(target.width), Float(target.height), support, max(0, minimumPixelVariance))
        let settings = SplatViewRecord(camera: camera.uniforms, counts: SIMD4(UInt32(count), degree.rawValue, 0, 0), lower: SIMD4(minBounds, 0), upper: SIMD4(maxBounds, 0), extent: extent)
        let constants = try graph.scratch.allocate(settings)
        let indirect = try graph.scratch.allocate(MTLDrawPrimitivesIndirectArguments(vertexCount: 4, instanceCount: 0, vertexStart: 0, baseInstance: 0))
        let order = try sorted(splats, harmonics: harmonics, uniforms: constants, indirect: indirect, into: &graph)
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
        _ splats: ViewportGeometryBuffer<ViewportGaussian>, harmonics: ViewportGeometryBuffer<SIMD4<Float>>, uniforms: ScratchSlice, indirect: ScratchSlice, into graph: inout PassGraph
    ) throws(RenderingError) -> (keys: any MTLBuffer, projections: any MTLBuffer) {
        let device = graph.commandQueue.device
        let count = max(1, splats.count)
        let keys = try device.buffer(of: SIMD2<UInt32>.self, count: count)
        let projections = try device.buffer(of: SIMD4<Float>.self, count: 3 * count)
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
