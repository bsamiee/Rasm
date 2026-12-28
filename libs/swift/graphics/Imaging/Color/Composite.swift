public import Color
public import ImagingLayout
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
public import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

public enum BlendingSpace: Hashable, Sendable {
    case sceneLinear(white: Float = 1, grey: Float = 0.18)
    case logarithmic(white: Float = 1, grey: Float = 0.18, latitude: Float = 10)
    case display(white: Float = 1)
    case signal

    public func parameters(_ mode: Blending_mode_code, luminance: SIMD3<Float> = Gamut.sRGB.luminanceWeights) throws(RenderingError) -> Blending_parameters {
        let stated: (space: Blending_space_code, white: Float, grey: Float, latitude: Float) =
            switch self {
            case .sceneLinear(let white, let grey): (.blending_space_code_scene_linear, white, grey, 0)
            case .logarithmic(let white, let grey, let latitude): (.blending_space_code_logarithmic, white, grey, latitude)
            case .display(let white): (.blending_space_code_display, white, 0, 0)
            case .signal: (.blending_space_code_signal, 1, 0, 0)
            }
        let isPivoted =
            switch self {
            case .sceneLinear(_, let grey): grey > 0 && grey.isFinite
            case .logarithmic(_, let grey, let latitude): grey > 0 && grey.isFinite && latitude > 1
            case .display, .signal: true
            }
        try RenderingError.require(stated.white > 0 && stated.white.isFinite && isPivoted, .parameters)
        return Blending_parameters(mode: mode, space: stated.space, white: stated.white, grey: stated.grey, latitude: stated.latitude, luminance: .init(x: luminance.x, y: luminance.y, z: luminance.z))
    }
}

@MemberwiseInit(.public) public struct ImageComposite: Sendable {
    @MemberwiseInit(.public) public struct Mask: Sendable {
        public var matte: (any MTLTexture)? = nil
        public var operation: Mask_operation_code = .mask_operation_code_multiply
        public var inverted: Bool = false
        public var key: Mask_key_code = .mask_key_code_alpha
        public var levels: SIMD2<Float> = SIMD2(0, 1)
        public var luminance: SIMD3<Float> = Gamut.sRGB.luminanceWeights

        fileprivate var record: ImageRecord {
            let value = Mask_parameters(matte: .init(), operation: operation, inverted: inverted ? 1 : 0, key: key, levels: levels, luminance: .init(x: luminance.x, y: luminance.y, z: luminance.z))
            return ImageRecord(value, attaching: [(\.matte, matte)])
        }
    }

    @MemberwiseInit(.public) public struct Placement: Sendable {
        public var picture: any MTLTexture
        public var frame: metal_packed_float3x2
        public var crop: (middle: SIMD2<Float>, size: SIMD2<Float>) = (SIMD2(repeating: 0.5), .one)
        public var corner: Float = 0
        public var composite: ImageComposite = ImageComposite()
    }

    public var mode: Blending_mode_code = .blending_mode_code_normal
    public var space: BlendingSpace = .sceneLinear()
    public var opacity: Float = 1
    public var alpha: Pixel_alpha_composition_mode_code = .sourceOver
    public var masks: [Mask] = []
    public var transmission: (any MTLTexture)? = nil
    public var luminance: SIMD3<Float> = Gamut.sRGB.luminanceWeights
    public var seed: UInt32 = 0

    private func record(ground: (any MTLTexture)?) throws(RenderingError) -> ImageRecord {
        let limit = Int(Composited_limit.composited_limit_masks.rawValue)
        try RenderingError.require(masks.count <= limit, .capacity(masks.count, limit: limit))
        try RenderingError.require((0...1).contains(opacity), .parameters)
        let settings = Composited_parameters(
            ground: .init(), transmission: .init(), blending: try space.parameters(mode, luminance: luminance), opacity: opacity, alpha: alpha, masks: UInt32(masks.count), seed: seed)
        return ImageRecord(settings, attaching: [(\.ground, ground), (\.transmission, transmission)], prefixed: false, followedBy: masks.map(\.record))
    }

    public func passes(backdrop: any MTLTexture, layer: any MTLTexture, into target: any MTLTexture) throws(RenderingError) -> [Pass] { try Self.passes([(layer, self)], over: backdrop, into: target) }

    public static func passes(_ layers: [(texture: any MTLTexture, composite: Self)], over backdrop: any MTLTexture, into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        let isHeld = backdrop === target
        try requireLayers(layers.count)
        let records = try layers.enumerated().map { index, layer throws(RenderingError) in try layer.composite.record(ground: isHeld || index > 0 ? nil : backdrop) }
        try ImageGPU.match(isHeld ? [] : [backdrop], target, sampling: layers.map(\.texture) + records.flatMap(\.reads))
        let extent = SIMD2(UInt32(target.width), UInt32(target.height))
        let draws = try zip(layers, records).map { layer, record throws(RenderingError) in
            let buffer = try target.device.buffer(copying: record.bytes.span)
            let accesses = record.reads.map { PassResourceUsage(resource: $0, access: .read(stages: .fragment)) }
            return Pass.RenderCommand.draw(
                .functions(vertex: "present_vertex", fragment: "composited", library: .rendering), .primitives(.triangle, vertexCount: 3),
                fragmentBindings: [.texture(1): .texture(layer.texture), .buffer(0): .buffer(buffer, accesses: accesses), .buffer(1): .value(extent)])
        }
        return [.render(into: target, load: isHeld ? .load : .dontCare, label: "Composited layers") { draws }]
    }

    public static func passes(_ layers: [Placement], onto target: any MTLTexture, load: MTLLoadAction = .load) throws(RenderingError) -> [Pass] {
        try requireLayers(layers.count)
        try ImageGPU.requireCompatible(layers.map(\.picture), target)
        try ImageGPU.requireDisjoint(layers.map(\.picture), from: target)
        let records = try layers.map { layer throws(RenderingError) in
            let composite = layer.composite
            try RenderingError.require(
                composite.masks.isEmpty && composite.transmission == nil && (0...1).contains(composite.opacity) && layer.crop.size.x > 0 && layer.crop.size.y > 0 && layer.corner.isFinite
                    && layer.corner >= 0, .parameters)
            return ImageGPU.attach(
                Placed_layer(
                    picture: .init(), frame: layer.frame, crop_middle: layer.crop.middle, crop_size: layer.crop.size, corner: layer.corner, opacity: composite.opacity,
                    blending: try composite.space.parameters(composite.mode, luminance: composite.luminance), alpha: composite.alpha, seed: composite.seed), [(\.picture, layer.picture)])
        }
        let accesses = layers.map { PassResourceUsage(resource: $0.picture, access: .read(stages: .fragment)) }
        let buffer = try target.device.buffer(copying: records.span)
        return [
            .render(into: target, load: load, label: "Placed layers") {
                .draw(
                    .functions(vertex: "present_vertex", fragment: "placed_layers", library: .rendering), .primitives(.triangle, vertexCount: 3),
                    fragmentBindings: [.buffer(0): .buffer(buffer, accesses: accesses), .buffer(1): .value(UInt32(records.count))])
            }
        ]
    }

    private static func requireLayers(_ count: Int) throws(RenderingError) {
        let limit = Int(Composited_limit.composited_limit_layers.rawValue)
        try RenderingError.require(1...limit ~= count, .capacity(count, limit: limit))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ImageWarp {
    public static func refraction(
        of source: any MTLTexture, through relief: (any MTLTexture) throws(RenderingError) -> [Pass], depth: SIMD2<Float>, refractiveIndex: Float = 1.5, dispersion: Float = 0,
        light: (any MTLTexture)? = nil, sampling: metal_sampling_code = .linear, share: Float = 1, coverage: (any MTLTexture)? = nil, into target: any MTLTexture
    ) throws(RenderingError) -> [Pass] {
        try ImageGPU.match([source] + (light.map { [$0] } ?? []), target)
        try RenderingError.require(refractiveIndex.isFinite && refractiveIndex > 0, .parameters)
        let surface = try ImageGPU.surface(target, format: .rgba16Float)
        let gain = metal_packed_float3x2(rows: (SIMD2(depth.x, 0), SIMD2(0, depth.y), .zero))
        let slopes = try Self.slopes(of: surface)
        let map = Map(
            .gradient(slopes: slopes.texture, offsets: surface, gain: gain, light: light ?? source, refraction: 1 - 1 / refractiveIndex, dispersion: dispersion), sampling: sampling, across: .mirror,
            down: .mirror)
        return try relief(surface) + slopes.passes + Self([map], share: share, shareCoverage: coverage).passes(from: source, into: target)
    }
}
