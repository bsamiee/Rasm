internal import EffectsLayout
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering

// --- [TYPES] ---------------------------------------------------------------------------

extension ViewportGaussian {
    public struct Harmonics: Sendable {
        public enum Degree: UInt32, Sendable {
            case constant
            case linear
            case quadratic
            case cubic

            public var coefficients: Int { Int((rawValue + 1) * (rawValue + 1)) }
        }

        public let coefficients: ViewportGeometryBuffer<SIMD4<Float>>
        public let degree: Degree

        public init(_ coefficients: ViewportGeometryBuffer<SIMD4<Float>>, degree: Degree) {
            self.coefficients = coefficients
            self.degree = degree
        }
    }

    @MemberwiseInit(.public) public struct Crop: Sendable {
        public var minimum = SIMD3<Float>(repeating: -.infinity)
        public var maximum = SIMD3<Float>(repeating: .infinity)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ViewportGeometryBuffer where Element == ViewportGaussian {
    public func splats(
        colored harmonics: ViewportGaussian.Harmonics, supportSigma: Float = 3, minimumPixelVariance: Float = 0.3, crop: ViewportGaussian.Crop = .init(), over positions: any MTLTexture,
        camera: ViewportCamera, into target: any MTLTexture, load: MTLLoadAction = .load, in graph: inout PassGraph
    ) throws(RenderingError) -> [Pass] {
        try requireMatchingExtent([positions], as: target)
        try RenderingError.require(harmonics.coefficients.count / harmonics.degree.coefficients >= count, .parameters)
        let support = min(max(Float.ulpOfOne.squareRoot(), supportSigma), 8)
        let extent = SIMD4(Float(target.width), Float(target.height), support, max(0, minimumPixelVariance))
        let settings = Pass.Argument.value(
            SplatViewRecord(
                camera: camera.uniforms, counts: SIMD4(UInt32(count), harmonics.degree.rawValue, 0, 0), lower: SIMD4(crop.minimum, 0), upper: SIMD4(crop.maximum, 0), extent: extent))
        let indirect = try graph.scratch.allocate(MTLDrawPrimitivesIndirectArguments(vertexCount: 4, instanceCount: 0, vertexStart: 0, baseInstance: 0))
        let padded = DescendingKeySort.paddedLength(for: count)
        let keys = try graph.buffer(of: SIMD2<UInt32>.self, count: padded, label: "Viewport.Splats.Keys")
        let projections = try graph.buffer(of: SIMD4<Float>.self, count: 3 * max(1, count), label: "Viewport.Splats.Projections")
        let project = EffectLibrary.pass(
            "viewport_splat_keys",
            buffers: [
                .buffer(keys), .buffer(buffer), settings, .buffer(harmonics.coefficients.buffer), .buffer(projections), .buffer(indirect.buffer, offset: indirect.offset)
            ], grid: .threads(MTLSize(width: padded, height: 1, depth: 1)))
        let sort = DescendingKeySort.passes(keys, length: padded) { kernel, buffers, grid in EffectLibrary.pass(kernel.function, buffers: buffers, grid: grid) }
        let quads = Pass.RenderCommand.draw(
            .viewport("viewport_splat_vertex", "viewport_splat_fragment"), .indirect(.triangleStrip, arguments: indirect.buffer, offset: indirect.offset),
            vertexBindings: [.buffer(1): .buffer(projections), .buffer(2): .buffer(keys)], fragmentBindings: [.texture(0): .texture(positions)], sharedBindings: [.buffer(0): settings])
        return [project] + sort + [Pass.render(descriptor: .color(target, load: load), label: "Viewport.GaussianSplats", [quads])]
    }
}
