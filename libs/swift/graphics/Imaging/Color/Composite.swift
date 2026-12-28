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
    public var selection: ImageSelection = ImageSelection()
    public var transmission: (any MTLTexture)? = nil
    public var luminance: SIMD3<Float> = Gamut.sRGB.luminanceWeights
    public var seed: UInt32 = 0

    private func record(ground: (any MTLTexture)?, placement: Placement? = nil) throws(RenderingError) -> ImageRecord {
        try RenderingError.require((0...1).contains(opacity), .parameters)
        let terms = try selection.records()
        let settings = Layer_parameters(
            ground: .init(), transmission: .init(), blending: try space.parameters(mode, luminance: luminance), opacity: opacity, alpha: alpha, terms: UInt32(terms.count), seed: seed,
            placed: placement == nil ? 0 : 1, corner: placement?.corner ?? 0, frame: placement?.frame ?? .init(), crop_middle: placement?.crop.middle ?? .zero, crop_size: placement?.crop.size ?? .zero
        )
        return ImageRecord(settings, attaching: [(\.ground, ground), (\.transmission, transmission)], prefixed: false, followedBy: terms)
    }

    public func passes(backdrop: any MTLTexture, layer: any MTLTexture, into target: any MTLTexture) throws(RenderingError) -> [Pass] { try Self.passes([(layer, self)], over: backdrop, into: target) }

    public static func passes(_ layers: [(texture: any MTLTexture, composite: Self)], over backdrop: any MTLTexture, into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        let isHeld = backdrop === target
        let records = try layers.enumerated().map { index, layer throws(RenderingError) in try layer.composite.record(ground: isHeld || index > 0 ? nil : backdrop) }
        try ImageGPU.match(isHeld ? [] : [backdrop], target, sampling: layers.map(\.texture) + records.flatMap(\.reads))
        return [try drawn(zip(layers, records).map { layer, record in (picture: layer.texture, record: record) }, into: target, load: isHeld ? .load : .dontCare)]
    }

    public static func passes(_ layers: [Placement], onto target: any MTLTexture, load: MTLLoadAction = .load) throws(RenderingError) -> [Pass] {
        let records = try layers.map { layer throws(RenderingError) in
            try RenderingError.require(layer.crop.size.x > 0 && layer.crop.size.y > 0 && layer.corner.isFinite && layer.corner >= 0, .parameters)
            return try layer.composite.record(ground: nil, placement: layer)
        }
        let reads = layers.map(\.picture) + records.flatMap(\.reads)
        try ImageGPU.requireCompatible(reads, target)
        try ImageGPU.requireDisjoint(reads, from: target)
        return [try drawn(zip(layers, records).map { layer, record in (picture: layer.picture, record: record) }, into: target, load: load)]
    }

    private static func drawn(_ layers: [(picture: any MTLTexture, record: ImageRecord)], into target: any MTLTexture, load: MTLLoadAction) throws(RenderingError) -> Pass {
        try requireLayers(layers.count)
        let extent = SIMD2(UInt32(target.width), UInt32(target.height))
        let draws = try layers.map { layer throws(RenderingError) in
            let buffer = try target.device.buffer(copying: layer.record.bytes.span)
            let accesses = layer.record.reads.map { PassResourceUsage(resource: $0, access: .read(stages: .fragment)) }
            return Pass.RenderCommand.draw(
                .functions(vertex: "present_vertex", fragment: "imaging_layer", library: .imaging), .primitives(.triangle, vertexCount: 3),
                fragmentBindings: [.texture(1): .texture(layer.picture), .buffer(0): .buffer(buffer, accesses: accesses), .buffer(1): .value(extent)])
        }
        return .render(into: target, load: load, label: "Layers") { draws }
    }

    private static func requireLayers(_ count: Int) throws(RenderingError) {
        let limit = Int(Layer_limit.layer_limit_layers.rawValue)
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
