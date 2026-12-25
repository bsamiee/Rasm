public import Color
public import ImagingLayout
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct ImageComposite: Sendable {
    @MemberwiseInit(.public) public struct Mask: Sendable {
        public var matte: (any MTLTexture)? = nil
        public var operation: MaskOperation = .multiply
        public var inverted: Bool = false
        public var key: MaskKey = .alpha
        public var levels: SIMD2<Float> = SIMD2(0, 1)
        public var luminance: SIMD3<Float> = Gamut.sRGB.luminanceWeights

        fileprivate var record: ImageRecord {
            let value = MaskParameters(matte: .init(), operation: operation, inverted: inverted ? 1 : 0, key: key, levels: levels, luminance: .init(x: luminance.x, y: luminance.y, z: luminance.z))
            return ImageRecord(value, attaching: [(\.matte, matte)])
        }
    }

    public var mode: ShaderBlendMode = .normal
    public var opacity: Float = 1
    public var alpha: AlphaCompositionMode = .sourceOver
    public var masks: [Mask] = []

    public func passes(backdrop: any MTLTexture, layer: any MTLTexture, into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        try ImageGPU.match([backdrop], target)
        try RenderingError.require((0...1).contains(opacity) && UInt32(exactly: masks.count) != nil, .parameters)
        let settings = CompositedParameters(mode: mode, opacity: opacity, alpha: alpha, masks: UInt32(masks.count))
        let record = ImageRecord(settings, prefixed: false, followedBy: masks.map(\.record))
        try ImageGPU.requireDisjoint([layer] + record.reads, from: target)
        let buffer = try target.device.buffer(copying: record.bytes.span)
        return [ImageGPU.kernel("composited", into: target, reading: [backdrop, layer], buffers: [.buffer(buffer), ImageGPU.origin], indirectReads: record.reads)]
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ImageWarp {
    public static func refraction(
        of source: any MTLTexture, through relief: (any MTLTexture) throws(RenderingError) -> [Pass], depth: SIMD2<Float>, refractiveIndex: Float = 1.5, dispersion: Float = 0,
        light: (any MTLTexture)? = nil, sampling: TextureSampling = .linear, share: Float = 1, coverage: (any MTLTexture)? = nil, into target: any MTLTexture
    ) throws(RenderingError) -> [Pass] {
        try ImageGPU.match([source] + (light.map { [$0] } ?? []), target)
        try RenderingError.require(refractiveIndex.isFinite && refractiveIndex > 0, .parameters)
        let surface = try ImageGPU.surface(target, format: .rgba16Float)
        let gain = PackedFloat3x2(rows: (SIMD2(depth.x, 0), SIMD2(0, depth.y), .zero))
        let map = Map(
            .gradient(height: surface, offsets: surface, gain: gain, light: light ?? source, refraction: 1 - 1 / refractiveIndex, dispersion: dispersion), sampling: sampling, across: .mirror,
            down: .mirror)
        return try relief(surface) + Self([map], share: share, shareCoverage: coverage).passes(from: source, into: target)
    }
}
