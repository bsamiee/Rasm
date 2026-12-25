public import Color
public import ImagingLayout
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

<<<<<<< rebuild
@MemberwiseInit(.public) public struct ImageComposite: Sendable {
    @MemberwiseInit(.public) public struct Mask: Sendable {
        public var matte: (any MTLTexture)? = nil
        public var operation: MaskOperation = .multiply
        public var inverted: Bool = false
        public var key: MaskKey = .alpha
        public var levels: SIMD2<Float> = SIMD2(0, 1)
        public var luminance: SIMD3<Float> = Gamut.sRGB.luminanceWeights
||||||| base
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
=======
public enum BlendingSpace: Hashable, Sendable {
    case sceneLinear(white: Float = 1, grey: Float = 0.18)
    case logarithmic(white: Float = 1, grey: Float = 0.18, latitude: Float = 10)
    case display(white: Float = 1)
    case signal

    public func parameters(_ mode: ShaderBlendMode, luminance: SIMD3<Float> = PerceptualColor.rec709LuminanceWeightsFloat) -> BlendingParameters {
        let stated: (space: BlendingSpaceCode, white: Float, grey: Float, latitude: Float) =
            switch self {
            case .sceneLinear(let white, let grey): (.sceneLinear, white, grey, 0)
            case .logarithmic(let white, let grey, let latitude): (.logarithmic, white, grey, latitude)
            case .display(let white): (.display, white, 0, 0)
            case .signal: (.signal, 1, 0, 0)
            }
        return BlendingParameters(
            mode: mode, space: stated.space, white: stated.white, grey: stated.grey, latitude: stated.latitude, luminance: .init(x: luminance.x, y: luminance.y, z: luminance.z))
    }
}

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
>>>>>>> shaders

        fileprivate var record: ImageRecord {
            let value = MaskParameters(matte: .init(), operation: operation, inverted: inverted ? 1 : 0, key: key, levels: levels, luminance: .init(x: luminance.x, y: luminance.y, z: luminance.z))
            return ImageRecord(value, attaching: [(\.matte, matte)])
        }
    }

<<<<<<< rebuild
    public var mode: ShaderBlendMode = .normal
    public var opacity: Float = 1
    public var alpha: AlphaCompositionMode = .sourceOver
    public var masks: [Mask] = []
||||||| base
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
=======
    public var mode: ShaderBlendMode
    public var space: BlendingSpace
    public var opacity: Float
    public var alpha: AlphaCompositionMode
    public var masks: [Mask]
    public var transmission: (any MTLTexture)?
    public var luminance: SIMD3<Float>
    public var seed: UInt32

    public init(
        mode: ShaderBlendMode = .normal, space: BlendingSpace = .sceneLinear(), opacity: Float = 1, alpha: AlphaCompositionMode = .sourceOver, masks: [Mask] = [],
        transmission: (any MTLTexture)? = nil, luminance: SIMD3<Float> = PerceptualColor.rec709LuminanceWeightsFloat, seed: UInt32 = 0
    ) {
        self.mode = mode
        self.space = space
        self.opacity = opacity
        self.alpha = alpha
        self.masks = masks
        self.transmission = transmission
        self.luminance = luminance
        self.seed = seed
    }
>>>>>>> shaders

<<<<<<< rebuild
    public func passes(backdrop: any MTLTexture, layer: any MTLTexture, into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        try ImageGPU.match([backdrop], target)
        try RenderingError.require((0...1).contains(opacity) && UInt32(exactly: masks.count) != nil, .parameters)
        let settings = CompositedParameters(mode: mode, opacity: opacity, alpha: alpha, masks: UInt32(masks.count))
        let record = ImageRecord(settings, prefixed: false, followedBy: masks.map(\.record))
        try ImageGPU.requireDisjoint([layer] + record.reads, from: target)
        let buffer = try target.device.buffer(copying: record.bytes.span)
        return [ImageGPU.kernel("composited", into: target, reading: [backdrop, layer], buffers: [.buffer(buffer)], indirectReads: record.reads)]
||||||| base
    public func pass(backdrop: any MTLTexture, layer: any MTLTexture, into target: any MTLTexture) throws(RenderingError) -> Pass {
        try ImageGPU.match([backdrop], target)
        try RenderingError.require((0...1).contains(opacity) && UInt32(exactly: masks.count) != nil, .parameters)
        let settings = CompositedParameters(mode: mode, opacity: opacity, alpha: alpha, masks: UInt32(masks.count))
        let record = ImageRecord(settings, prefixed: false, followedBy: masks.map(\.record))
        try ImageGPU.requireDisjoint([layer] + record.reads, from: target)
        let buffer = try target.device.buffer(copying: record.bytes.span)
        return ImageGPU.kernel("composited", into: target, reading: [backdrop, layer], buffers: [.buffer(buffer)], indirectReads: record.reads)
=======
    private func record(ground: (any MTLTexture)?) throws(RenderingError) -> ImageRecord {
        let blending = space.parameters(mode, luminance: luminance)
        let pivots = blending.space == .display || blending.space == .signal || (blending.grey > 0 && blending.grey.isFinite)
        try RenderingError.require((0...1).contains(opacity) && masks.count <= Int(CompositedLimit.masks.rawValue), .parameters)
        try RenderingError.require(blending.white > 0 && blending.white.isFinite && pivots && (blending.space != .logarithmic || blending.latitude > 1), .parameters)
        let settings = CompositedParameters(
            ground: .init(), transmission: .init(), blending: blending, opacity: opacity, alpha: alpha, masks: UInt32(masks.count), seed: seed)
        return ImageRecord(settings, attaching: [(\.ground, ground), (\.transmission, transmission)], prefixed: false, followedBy: masks.map(\.record))
    }

    public static func pass(_ layers: [(texture: any MTLTexture, composite: ImageComposite)], over backdrop: any MTLTexture, into target: any MTLTexture) throws(RenderingError) -> Pass {
        let held = backdrop === target
        try RenderingError.require((1...Int(CompositedLimit.layers.rawValue)).contains(layers.count), .parameters)
        let records = try layers.enumerated().map { index, layer throws(RenderingError) in try layer.composite.record(ground: held || index > 0 ? nil : backdrop) }
        try ImageGPU.match(held ? [] : [backdrop], target, sampling: layers.map(\.texture) + records.flatMap(\.reads))
        let extent = SIMD2(UInt32(target.width), UInt32(target.height))
        let draws = try zip(layers, records).map { layer, record throws(RenderingError) in
            let buffer = try target.device.buffer(copying: record.bytes.span)
            let accesses = record.reads.map { PassResourceUsage(resource: $0, access: .read(stages: .fragment)) }
            return Pass.RenderCommand.draw(
                .functions(vertex: "present_vertex", fragment: "composited", library: .rendering), .primitives(.triangle, vertexCount: 3),
                fragmentBindings: [.texture(1): .texture(layer.texture), .buffer(0): .buffer(buffer, accesses: accesses), .buffer(1): .value(extent)])
        }
        return .render(descriptor: .color(target, load: held ? .load : .dontCare), label: "Composited layers", draws)
>>>>>>> shaders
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
<<<<<<< rebuild
        let map = Map(
            .gradient(height: surface, offsets: surface, gain: gain, light: light ?? source, refraction: 1 - 1 / refractiveIndex, dispersion: dispersion), sampling: sampling, across: .mirror,
||||||| base
        let map = ImageWarp.Map(
            .gradient(height: relief, offsets: relief, gain: gain, light: light ?? source, refraction: 1 - 1 / refractiveIndex, dispersion: dispersion), sampling: sampling, across: .mirror,
=======
        let slopes = try ImageWarp.slopes(of: relief)
        let map = ImageWarp.Map(
            .gradient(slopes: slopes.texture, offsets: relief, gain: gain, light: light ?? source, refraction: 1 - 1 / refractiveIndex, dispersion: dispersion), sampling: sampling, across: .mirror,
>>>>>>> shaders
            down: .mirror)
<<<<<<< rebuild
        return try relief(surface) + Self([map], share: share, shareCoverage: coverage).passes(from: source, into: target)
||||||| base
        return [try pass(into: relief), try ImageWarp([map], share: share, shareCoverage: coverage).pass(from: source, into: target)]
=======
        return [try pass(into: relief), slopes.pass, try ImageWarp([map], share: share, shareCoverage: coverage).pass(from: source, into: target)]
>>>>>>> shaders
    }
}
