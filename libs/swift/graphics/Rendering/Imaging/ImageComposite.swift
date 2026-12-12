public import Encoding
public import ImagingLayout
public import ShadingLayout
@unsafe @preconcurrency public import Metal

// --- [MODELS] --------------------------------------------------------------------------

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
            luminance: SIMD3<Float> = SIMD3(0.2126, 0.7152, 0.0722)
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

    public func pass(backdrop: any MTLTexture, layer: any MTLTexture, into target: any MTLTexture) throws(DomainError<MetalPipelineReason>) -> Pass {
        try ImageGPU.match([backdrop], target, "Image composite")
        try ImageGPU.require(
            (0...1).contains(opacity) && layer !== target && UInt32(exactly: masks.count) != nil && masks.allSatisfy { mask in mask.matte !== target }, "Image composite",
            "Opacity must be in 0...1 and the layer and masks must use distinct textures from the destination")
        let settings = CompositedParameters(mode: mode, opacity: opacity, alpha: alpha, masks: UInt32(masks.count))
        let record = ImageRecord(settings, prefixed: false, followedBy: masks.map(\.record))
        let buffer = try ImageGPU.buffer(record.bytes, on: target.device)
        return ImageGPU.kernel("composited", into: target, reading: [backdrop, layer], buffers: [.buffer(buffer), ImageGPU.origin], indirectReads: record.reads)
    }
}

extension ImageGlassRelief {
    public func refract(_ source: any MTLTexture, into target: any MTLTexture, depth: SIMD2<Float>, sampling: TextureSampling = .linear) throws(DomainError<MetalPipelineReason>) -> [Pass] {
        try ImageGPU.match([source], target, "Glass refraction")
        let relief = try ImageGPU.surface(target, format: .rgba16Float)
        let refracted = try ImageGPU.surface(target, format: .rgba16Float)
        let gain = PackedFloat3x2(rows: (SIMD2(depth.x, 0), SIMD2(0, depth.y), .zero))
        let opticalMap = ImageWarp.Map(.gradient(height: relief, offsets: relief, gain: gain), sampling: sampling)
        return [try pass(into: relief), try ImageWarp([opticalMap]).pass(from: source, into: refracted), try ImageComposite().pass(backdrop: source, layer: refracted, into: target)]
    }
}
