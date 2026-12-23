public import Color
public import ImagingLayout
@unsafe @preconcurrency public import Metal
public import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

public struct ImageComposite: Sendable {
    public struct Mask: Sendable {
        public var matte: (any MTLTexture)?
        public var operation: MaskOperation
        public var inverted: Bool
        public var key: MaskKey
        public var levels: SIMD2<Float>
        public var luminance: SIMD3<Float>

        public init(
            matte: (any MTLTexture)? = nil, operation: MaskOperation = .multiply, inverted: Bool = false, key: MaskKey = .alpha, levels: SIMD2<Float> = SIMD2(0, 1),
            luminance: SIMD3<Float> = PerceptualColor.rec709LuminanceWeightsFloat
        ) {
            self.matte = matte
            self.operation = operation
            self.inverted = inverted
            self.key = key
            self.levels = levels
            self.luminance = luminance
        }

        fileprivate var record: ImageRecord {
            let value = MaskParameters(matte: .init(), operation: operation, inverted: inverted ? 1 : 0, key: key, levels: levels, luminance: .init(x: luminance.x, y: luminance.y, z: luminance.z))
            return ImageRecord(value, attaching: [(\.matte, matte)])
        }
    }

    public var mode: ShaderBlendMode
    public var opacity: Float
    public var alpha: AlphaCompositionMode
    public var masks: [Mask]

    public init(mode: ShaderBlendMode = .normal, opacity: Float = 1, alpha: AlphaCompositionMode = .sourceOver, masks: [Mask] = []) {
        self.mode = mode
        self.opacity = opacity
        self.alpha = alpha
        self.masks = masks
    }

    public func pass(backdrop: any MTLTexture, layer: any MTLTexture, into target: any MTLTexture) throws(RenderingError) -> Pass {
        try ImageGPU.match([backdrop], target)
        try RenderingError.require((0...1).contains(opacity) && UInt32(exactly: masks.count) != nil, .parameters)
        let settings = CompositedParameters(mode: mode, opacity: opacity, alpha: alpha, masks: UInt32(masks.count))
        let record = ImageRecord(settings, prefixed: false, followedBy: masks.map(\.record))
        try ImageGPU.requireDisjoint([layer] + record.reads, from: target)
        let buffer = try target.device.buffer(copying: record.bytes.span)
        return ImageGPU.kernel("composited", into: target, reading: [backdrop, layer], buffers: [.buffer(buffer), ImageGPU.origin], indirectReads: record.reads)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ImageGlassRelief {
    public func refract(
        _ source: any MTLTexture, into target: any MTLTexture, depth: SIMD2<Float>, refractiveIndex: Float = 1.5, dispersion: Float = 0, light: (any MTLTexture)? = nil,
        sampling: TextureSampling = .linear, share: Float = 1, coverage: (any MTLTexture)? = nil
    ) throws(RenderingError) -> [Pass] {
        try ImageGPU.match([source] + (light.map { [$0] } ?? []), target)
        try RenderingError.require(refractiveIndex.isFinite && refractiveIndex > 0, .parameters)
        let relief = try ImageGPU.surface(target, format: .rgba16Float)
        let gain = PackedFloat3x2(rows: (SIMD2(depth.x, 0), SIMD2(0, depth.y), .zero))
        let map = ImageWarp.Map(
            .gradient(height: relief, offsets: relief, gain: gain, light: light ?? source, refraction: 1 - 1 / refractiveIndex, dispersion: dispersion), sampling: sampling, across: .mirror,
            down: .mirror)
        return [try pass(into: relief), try ImageWarp([map], share: share, shareCoverage: coverage).pass(from: source, into: target)]
    }
}
