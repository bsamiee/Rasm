internal import Algorithms
internal import Foundation
public import ImagingLayout
@unsafe @preconcurrency public import Metal
public import Rendering
public import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

// --- [RECORDS]

public protocol ColorRecord: ShaderRecord { static var alpha: shading_color_alpha { get } }

extension ColorRecord {
    public static var library: Pass.Library { .imaging }
    public static var alpha: shading_color_alpha { .straight }
}

// --- [PROGRAMS]

public struct ImageColorStep: Sendable {
    fileprivate let function: String
    fileprivate let bytes: Data
    fileprivate let reads: [any MTLTexture]
    fileprivate let alpha: (input: shading_color_alpha, output: shading_color_alpha)
    fileprivate let refusals: [RenderingError.Refusal]

    internal init<Record: BitwiseCopyable>(
        _ function: String, _ record: Record, rows: RecordRows = RecordRows(), attaching handles: [(WritableKeyPath<Record, shading_texture_table>, (any MTLTexture)?)] = [],
        reading held: [any MTLTexture] = [], in space: imaging_working_space = .stored, alpha: (input: shading_color_alpha, output: shading_color_alpha) = (.straight, .straight)
    ) {
        let authored = AuthoredRecord(Pass.attach(record, handles)).followed(by: rows)
        let body = authored.bytes
        let padding = Data(count: RecordArena.aligned(body.count) - body.count)
        var header = imaging_color_step()
        (header.stride, header.space) = (UInt32(MemoryLayout<imaging_color_step>.stride + body.count + padding.count), space)
        (self.function, reads, self.alpha, refusals) = (function, handles.compactMap(\.1) + held, alpha, authored.refusals)
        bytes = RecordRows([header]).bytes + body + padding
    }

    public init(_ step: ColorStep) {
        let (record, form, name) = (step.authored, imaging_color_step_alpha(step.code), step.code.function)
        let follows = !record.members.isEmpty
        let refused = follows ? [RenderingError.Refusal(.unfit, at: name, stating: "The step follows a field, which an effect reads and a program over a texture does not")] : []
        (function, reads, alpha, refusals) = (name, [], (form, form), record.refusals + refused)
        bytes = record.bytes + Data(count: RecordArena.aligned(record.bytes.count) - record.bytes.count)
    }

    public init<Record: ColorRecord & BitwiseCopyable>(_ record: Record, attaching handles: [(WritableKeyPath<Record, shading_texture_table>, (any MTLTexture)?)] = []) {
        self.init(Record.function, record, attaching: handles, alpha: (Record.alpha, Record.alpha))
    }
}

public struct ImageColorProgram: Sendable {
    private let linkage: FunctionLinkage
    private let records: Pass.Argument
    private let reads: [any MTLTexture]

    public init(_ steps: [ImageColorStep], on device: any MTLDevice, alpha: shading_color_alpha = .premultiplied, outputAlpha: shading_color_alpha? = nil) throws(RenderingError) {
        try RenderingError.require(none: steps.flatMap(\.refusals))
        let encoded = try Self.convertingAlpha(in: steps, from: alpha, to: outputAlpha ?? alpha)
        reads = Array(encoded.lazy.flatMap(\.reads).uniqued(on: { ObjectIdentifier($0) }))
        try RenderingError.require(reads.allSatisfy { texture in texture.device === device }, .sameDevice)
        records = .buffer(try device.buffer(copying: encoded.flatMap(\.bytes).span), accesses: reads.map { PassResourceUsage(resource: $0, access: .read(stages: .dispatch)) })
        linkage = FunctionLinkage(chain: FunctionLinkage.Chain(name: "imaging_color_steps", steps: encoded.map(\.function), advance: "imaging_next_step", inputs: 4))
    }

    private static func convertingAlpha(in steps: [ImageColorStep], from input: shading_color_alpha, to output: shading_color_alpha) throws(RenderingError) -> [ImageColorStep] {
        let previous = chain(CollectionOfOne(input), steps.lazy.map(\.alpha.output))
        let following = chain(steps.lazy.map(Optional.some), CollectionOfOne(nil))
        let encoded = zip(previous, following).flatMap { from, step -> [ImageColorStep] in
            let to = step?.alpha.input ?? output
            let conversion: ImageColorStep? = from == to ? nil : to == .straight ? .unpremultiply : .premultiply
            return [conversion, step].compactMap(\.self)
        }
        try RenderingError.require(!encoded.isEmpty, .requiredInput)
        return encoded
    }

    public func passes(
        from source: any MTLTexture, origin: shading_kernel_origin = .init(), in whole: shading_kernel_origin = .init(), into target: any MTLTexture
    ) throws(RenderingError) -> [Pass] {
        try ImageGPU.match([source], target)
        try RenderingError.requireDisjoint(reads, from: target)
        let extent = MTLSize(width: target.width, height: target.height, depth: 1)
        return [Pass("imaging_color_program", bindings: Pass.bindings([target, source], buffers: [records, .value(imaging_color_part(origin: origin, whole: whole))]), library: .imaging, linkage: linkage, grid: .threads(extent))]
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ImageColorStep {
    public static let premultiply = Self("imaging_premultiplied", (), alpha: (.straight, .premultiplied))
    public static let unpremultiply = Self("imaging_unpremultiplied", (), alpha: (.premultiplied, .straight))
    public static let opaque = Self("imaging_opaque", ())
    public static let normals = Self("imaging_normals", ())

    public static func depth(_ coding: shading_camera_depth) throws(RenderingError) -> Self {
        try RenderingError.require(coding.scale.isFinite && coding.scale != 0 && coding.offset.isFinite && !coding.empty.isNaN, .parameters)
        return Self("imaging_depth", coding)
    }

    public static func depth(metersPerUnit scale: Float) throws(RenderingError) -> Self { try depth(shading_camera_depth(scale: scale, offset: 0, empty: .infinity, reciprocal: 0)) }

    public static func cube(
        _ volume: any MTLTexture, minimum: SIMD3<Float> = .zero, maximum: SIMD3<Float> = .one, interpolation: imaging_lut_interpolation = .imaging_lut_interpolation_tetrahedral, keepingTone tone: Float = 0,
        color: Float = 0, extended: Bool = true, in space: imaging_working_space = .display
    ) throws(RenderingError) -> Self {
        try RenderingError.require(volume.textureType == .type3D && volume.height == volume.width && volume.depth == volume.width, .textureType(.type3D))
        var record = imaging_cube(size: volume.width, minimum: minimum, maximum: maximum, interpolation: interpolation, keptTone: tone, keptColor: color, isExtended: extended)
        record.volume = .init(handle: volume.gpuResourceID._impl)
        return Self(imaging_cube.function, record, reading: [volume], in: space)
    }

    public static func halftone(_ screens: ImagePrint.Screens, corner: SIMD2<Float>? = nil) -> Self { screens.step(at: corner) }
}

// --- [RECORDS]

extension imaging_photoreceptor: ColorRecord { public static let function = "imaging_photoreceptor" }
extension imaging_matte: ColorRecord { public static let function = "imaging_matte" }
extension imaging_edge_source: ColorRecord { public static let function = "imaging_edge_source" }
extension imaging_world_position: ColorRecord { public static let function = "imaging_world_position" }

extension imaging_difference_settings: ColorRecord {
    public static let function = "imaging_difference_shown"
    public static let alpha = shading_color_alpha.premultiplied
}

extension imaging_overlay: ColorRecord {
    public static let function = "imaging_overlaid"
    public static let alpha = shading_color_alpha.premultiplied
}

extension imaging_density_picture: ColorRecord {
    public static let function = "imaging_density_step"
    public static let alpha = shading_color_alpha.premultiplied
}

extension imaging_picture_grain: ColorRecord {
    public static let function = "imaging_picture_grain"
    public static let alpha = shading_color_alpha.premultiplied
}
