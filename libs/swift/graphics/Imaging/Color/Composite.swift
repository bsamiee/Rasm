internal import Algorithms
public import Color
internal import Foundation
public import ImagingLayout
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
internal import OrderedCollections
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
        public var frame: metal_packed_float3x2? = nil
        public var crop: (middle: SIMD2<Float>, size: SIMD2<Float>) = (SIMD2(repeating: 0.5), .one)
        public var corner: Float = 0
        public var composite: ImageComposite = ImageComposite()

        fileprivate var named: [any MTLTexture] { [picture, composite.transmission, composite.mask].compactMap(\.self) }

        fileprivate func record(numbering number: (any MTLTexture) -> UInt64, chain: Int?) throws(RenderingError) -> Layer_parameters {
            try RenderingError.require((0...1).contains(composite.opacity) && crop.size.x > 0 && crop.size.y > 0 && corner.isFinite && corner >= 0, .parameters)
            return Layer_parameters(
                picture: .init(handle: number(picture)), transmission: .init(handle: composite.transmission.map(number) ?? 0), mask: .init(handle: composite.mask.map(number) ?? 0),
                blending: try composite.space.parameters(composite.mode, luminance: composite.luminance), opacity: composite.opacity, alpha: composite.alpha,
                fields: chain.map { index in UInt32(index + 1) } ?? 0, seed: composite.seed, placed: frame == nil ? 0 : 1, corner: corner, frame: frame ?? .init(), crop_middle: crop.middle,
                crop_size: crop.size)
        }
    }

    public var mode: Blending_mode_code = .blending_mode_code_normal
    public var space: BlendingSpace = .sceneLinear()
    public var opacity: Float = 1
    public var alpha: Pixel_alpha_composition_mode_code = .sourceOver
    public var mask: (any MTLTexture)? = nil
    public var selection: Field? = nil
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
        let fields = OrderedSet(layers.compactMap(\.composite.selection))
        let chains = try fields.map { field throws(RenderingError) in try field.chain(on: canvas, over: target, made: made) }
        let records = try layers.map { layer throws(RenderingError) in
            try layer.record(numbering: { texture in numbers[ObjectIdentifier(texture)] ?? 0 }, chain: layer.composite.selection.flatMap(fields.firstIndex(of:)))
        }
        let pictures = named + chains.flatMap(\.pictures)
        try RenderingError.requireDisjoint(pictures, from: target)
        let laid = pictures.enumerated().compactMap { index, texture in
            imaging_layers_role(rawValue: imaging_layers_role.laid.rawValue + UInt32(index)).map { role in (role, Pass.Plan.Resource?.some(.texture(texture))) }
        }
        let reading = Dictionary(uniqueKeysWithValues: laid).merging([.ground: isOnto ? nil : ground.map { .texture($0) }]) { _, ground in ground }
        let starts = chains.reductions(0) { start, chain in RecordArena.aligned(start + chain.record.chain.count) }.dropLast()
        let bytes = chains.reduce(into: Data()) { bytes, chain in bytes += Data(count: RecordArena.aligned(bytes.count) - bytes.count) + chain.record.chain }
        return Pass.Plan(reading: reading, writing: [.picture: .texture(target)], library: .imaging) { request, storage, size, refusal in
            unsafe records.withUnsafeBufferPointer { records in
                unsafe bytes.withUnsafeBytes { bytes in
                    let fields = unsafe starts.map { start in unsafe bytes.baseAddress.unsafelyUnwrapped + start }
                    return unsafe fields.withUnsafeBufferPointer { fields in
                        let stack = unsafe imaging_layers(
                            layers: records.baseAddress, layer_count: records.count, fields: fields.baseAddress, field_count: fields.count, canvas: canvas, onto: isOnto ? 1 : 0)
                        return unsafe withUnsafePointer(to: stack) { stack in unsafe imaging_layers_plan(stack, request, storage, size, refusal) }
                    }
                }
            }
        }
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
