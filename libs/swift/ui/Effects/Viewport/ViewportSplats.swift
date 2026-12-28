internal import EffectsLayout
internal import Imaging
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
internal import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

extension ViewportGaussian {
    @MemberwiseInit(.public) public struct Harmonics: Sendable {
        public enum Degree: UInt32, Sendable {
            case constant
            case linear
            case quadratic
            case cubic

            public var coefficients: Int { Int((rawValue + 1) * (rawValue + 1)) }
        }

        @Init(label: "_") public let coefficients: ViewportGeometryBuffer<ViewportGaussian.Harmonic>
        public let degree: Degree
    }

    @MemberwiseInit(.public) public struct Crop: Sendable {
        public var minimum: SIMD3<Float> = SIMD3(repeating: -.infinity)
        public var maximum: SIMD3<Float> = SIMD3(repeating: .infinity)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Pass.RenderShader {
    static func viewport(_ vertex: String, _ fragment: String, constants: FunctionConstants = [:], blends: [PipelineBlendMode] = [.premultipliedAlpha], masks: [MTLColorWriteMask] = []) -> Self {
        .functions(vertex: vertex, fragment: fragment, library: .bundle(EffectLibrary.bundle), constants: constants, blendModes: blends, writeMasks: masks)
    }
}

extension MTL4RenderPassDescriptor {
    static func behind(_ depth: any MTLTexture, into target: any MTLTexture, load: MTLLoadAction) throws(RenderingError) -> sending MTL4RenderPassDescriptor {
        try RenderingError.require(depth.pixelFormat.isDepth, .pixelFormat(depth.pixelFormat))
        let descriptor = MTL4RenderPassDescriptor.color(target, load: load)
        descriptor.depthAttachment.texture = depth
        descriptor.depthAttachment.loadAction = .load
        descriptor.depthAttachment.storeAction = .store
        return descriptor
    }
}

extension ViewportGeometryBuffer where Element == ViewportGaussian {
    public func splats(
        colored harmonics: ViewportGaussian.Harmonics, supportSigma: Float = 3, minimumPixelVariance: Float = 0.3, crop: ViewportGaussian.Crop = .init(), behind depth: any MTLTexture, camera: Camera,
        into target: any MTLTexture, load: MTLLoadAction = .load, in graph: inout PassGraph
    ) throws(RenderingError) -> [Pass] {
        try target.requireExtent(of: [depth])
        try RenderingError.require(harmonics.coefficients.count / harmonics.degree.coefficients >= count, .parameters)
        let support = held(supportSigma, in: Float.ulpOfOne.squareRoot()...8)
        let settings = Pass.Argument.value(
            shader_splat_view(
                camera: try camera.flatView(of: target), lower: crop.minimum, upper: crop.maximum, support: support, variance: max(0, minimumPixelVariance), count: UInt32(count),
                degree: harmonics.degree.rawValue))
        let indirect = try graph.scratch.allocate(MTLDrawPrimitivesIndirectArguments(vertexCount: 4, instanceCount: 0, vertexStart: 0, baseInstance: 0))
        let length = max(1, count)
        let keys = try graph.buffer(of: SIMD2<UInt32>.self, count: length, label: "Viewport.Splats.Keys")
        let projections = try graph.buffer(of: shader_splat_projection.self, count: length, label: "Viewport.Splats.Projections")
        let project = EffectLibrary.pass(
            "viewport_splat_keys", buffers: [.buffer(keys), .buffer(buffer), settings, .buffer(harmonics.coefficients.buffer), .buffer(projections), .buffer(indirect.buffer, offset: indirect.offset)],
            grid: .threads(MTLSize(width: length, height: 1, depth: 1)))
        let sort = ImageSorting.pairs(in: keys, count: length, descending: true)
        let descriptor = try MTL4RenderPassDescriptor.behind(depth, into: target, load: load)
        let tested = try camera.depthState(on: target.device)
        let quads = Pass.RenderCommand.draw(
            .viewport("viewport_splat_vertex", "viewport_splat_fragment"), .indirect(.triangleStrip, arguments: indirect.buffer, offset: indirect.offset),
            vertexBindings: [.buffer(1): .buffer(projections), .buffer(2): .buffer(keys)], sharedBindings: [.buffer(0): settings], state: tested)
        return [project] + sort + [Pass.render(descriptor: descriptor, label: "Viewport.GaussianSplats") { quads }]
    }
}
