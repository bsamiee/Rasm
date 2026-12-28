internal import Algorithms
public import Color
internal import Encoding
public import ImagingLayout
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
internal import OrderedCollections
public import ParametersLayout
public import Rendering
public import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

@TaggedCodable(tag: "kind") public enum BlendingSpace: Hashable, Sendable {
    case sceneLinear(white: Float = 1, grey: Float = 0.18)
    case logarithmic(white: Float = 1, grey: Float = 0.18, latitude: Float = 10)
    case display(white: Float = 1)
    case signal

    public func parameters(_ mode: shading_blend_mode, luminance: SIMD3<Float> = Gamut.sRGB.luminanceWeights) throws(RenderingError) -> shading_blend_settings {
        let stated: (space: shading_blend_space, white: Float, grey: Float, latitude: Float) =
            switch self {
            case .sceneLinear(let white, let grey): (.shading_blend_space_scene_linear, white, grey, 0)
            case .logarithmic(let white, let grey, let latitude): (.shading_blend_space_logarithmic, white, grey, latitude)
            case .display(let white): (.shading_blend_space_display, white, 0, 0)
            case .signal: (.shading_blend_space_signal, 1, 0, 0)
            }
        let isPivoted =
            switch self {
            case .sceneLinear(_, let grey): grey > 0 && grey.isFinite
            case .logarithmic(_, let grey, let latitude): grey > 0 && grey.isFinite && latitude > 1
            case .display, .signal: true
            }
        try RenderingError.require(stated.white > 0 && stated.white.isFinite && isPivoted, .parameters)
        return shading_blend_settings(mode: mode, space: stated.space, white: stated.white, grey: stated.grey, latitude: stated.latitude, luminance: .init(luminance))
    }

    package func blending(_ mode: shading_blend_mode) -> shading_blend_settings {
        switch Result(catching: { () throws(RenderingError) in try parameters(mode) }) {
        case .success(let stated): stated
        case .failure: shading_blend_settings(mode: mode, space: .shading_blend_space_display, white: 1, grey: 0, latitude: 0, luminance: .luminance)
        }
    }
}

@MemberwiseInit(.public) public struct ImageComposite: Sendable {
    @MemberwiseInit(.public) public struct Placement: Sendable {
        public var picture: any MTLTexture
        public var frame: packed_float3x2? = nil
        public var crop: (middle: SIMD2<Float>, size: SIMD2<Float>) = (SIMD2(repeating: 0.5), .one)
        public var corner: Float = 0
        public var composite: ImageComposite = ImageComposite()

        fileprivate var named: [any MTLTexture] { [picture, composite.transmission, composite.selection?.matte].compactMap(\.self) }
        fileprivate var chosen: Field? { composite.selection.flatMap { selection in selection.matte == nil ? selection.stated : nil } }

        fileprivate func record(numbering number: (any MTLTexture) -> UInt64, chain: Int?) throws(RenderingError) -> imaging_layer {
            try RenderingError.require((0...1).contains(composite.opacity) && crop.size.x > 0 && crop.size.y > 0 && corner.isFinite && corner >= 0, .parameters)
            return imaging_layer(
                picture: .init(handle: number(picture)), transmission: .init(handle: composite.transmission.map(number) ?? 0), mask: .init(handle: composite.selection?.matte.map(number) ?? 0),
                blending: try composite.space.parameters(composite.mode, luminance: composite.luminance), opacity: composite.opacity, alpha: composite.alpha,
                fields: chain.map { index in UInt32(index + 1) } ?? 0, seed: composite.seed, placed: frame == nil ? 0 : 1, corner: corner, frame: frame ?? .init(), crop_middle: crop.middle,
                crop_size: crop.size)
        }
    }

    public var mode: shading_blend_mode = .shading_blend_mode_normal
    public var space: BlendingSpace = .sceneLinear()
    public var opacity: Float = 1
    public var alpha: shading_blend_operator = .source_over
    public var selection: Following? = nil
    public var transmission: (any MTLTexture)? = nil
    public var luminance: SIMD3<Float> = Gamut.sRGB.luminanceWeights
    public var seed: UInt32 = 0

    public static func plan(
        _ layers: [Placement], over ground: (any MTLTexture)? = nil, on canvas: imaging_canvas = .pixels, into target: any MTLTexture,
        made: (any PictureSource) throws(RenderingError) -> any MTLTexture = { _ throws(RenderingError) in throw .unmet(.requiredInput) }
    ) throws(RenderingError) -> Pass.Plan {
        let isOnto = ground === target
        let named = layers.flatMap(\.named).uniqued(on: ObjectIdentifier.init)
        let numbers = Dictionary(uniqueKeysWithValues: zip(named.map(ObjectIdentifier.init), UInt64(1)...))
        let fields = OrderedSet(layers.compactMap(\.chosen))
        let chains = try fields.map { field throws(RenderingError) in try field.chain(on: canvas, over: target, made: made) }
        let records = try layers.map { layer throws(RenderingError) in
            try layer.record(numbering: { texture in numbers[ObjectIdentifier(texture)] ?? 0 }, chain: layer.chosen.flatMap(fields.firstIndex(of:)))
        }
        let pictures = named + chains.flatMap(\.pictures)
        try RenderingError.requireDisjoint(pictures, from: target)
        let laid = pictures.enumerated().compactMap { index, texture in
            imaging_layers_role(rawValue: imaging_layers_role.laid.rawValue + UInt32(index)).map { role in (role, Pass.Plan.Resource?.some(.texture(texture))) }
        }
        let reading = Dictionary(uniqueKeysWithValues: laid).merging([.ground: isOnto ? nil : ground.map { .texture($0) }]) { _, ground in ground }
        let bytes = chains.map { chain in chain.record.chain }
        return Pass.Plan(reading: reading, writing: [.picture: .texture(target)], library: .imaging) { request, storage, size, refusal in
            let arena = RecordArena()
            defer { withExtendedLifetime(arena) {} }
            let fields = unsafe bytes.map { chain in unsafe UnsafeRawPointer(arena.copy(chain)) }
            return records.withUnsafeBufferPointer { records in
                fields.withUnsafeBufferPointer { fields in
                    let stack = unsafe imaging_layers(
                        layers: records.baseAddress, layer_count: records.count, fields: fields.baseAddress, field_count: fields.count, canvas: canvas, onto: isOnto ? 1 : 0)
                    return withUnsafePointer(to: stack) { stack in unsafe imaging_layers_plan(stack, request, storage, size, refusal) }
                }
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Following {
    private var isWhole: Bool { lane == .x && response == FieldResponse() }

    fileprivate var stated: Field { isWhole ? field : answered }

    fileprivate var matte: (any MTLTexture)? {
        switch field.record.pictures.first?.source {
        case .texture(let texture)? where isWhole && texture.textureType == .type2D && field == .picture(.texture(texture)): texture
        case .some, nil: nil
        }
    }
}
