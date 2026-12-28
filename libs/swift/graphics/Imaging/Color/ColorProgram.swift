internal import Algorithms
internal import Foundation
public import ImagingLayout
@unsafe @preconcurrency public import Metal
public import Rendering
public import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

// --- [RECORDS]

public protocol ColorRecord: ShaderRecord { static var code: imaging_color_step_code { get } }

extension ColorRecord {
    public static var library: Pass.Library { .imaging }
    public static var function: String { code.function }
}

// --- [PROGRAMS]

public struct ImageColorStep: Sendable {
    fileprivate let bytes: Data
    fileprivate let reads: [(offset: Int, texture: any MTLTexture)]
    fileprivate let refusals: [RenderingError.Refusal]

    internal init<Record: BitwiseCopyable>(
        _ code: imaging_color_step_code, _ record: Record, rows: RecordRows = RecordRows(), reading held: [(PartialKeyPath<Record>, (any MTLTexture)?)] = [], in space: imaging_working_space = .stored
    ) {
        let authored = AuthoredRecord(record).followed(by: rows)
        let body = authored.bytes
        let padding = Data(count: RecordArena.aligned(body.count) - body.count)
        let head = MemoryLayout<imaging_color_step>.stride
        var header = imaging_color_step()
        (header.stride, header.code, header.space) = (UInt32(head + body.count + padding.count), code, space)
        bytes = RecordRows([header]).bytes + body + padding
        reads = held.compactMap { member, texture in texture.map { texture in (offset: head + MemoryLayout<Record>.place(of: member), texture: texture) } }
        refusals = authored.refusals
    }

    public init(_ step: ColorStep) {
        let record = step.authored
        let follows = !record.members.isEmpty
        let refused =
            follows ? [RenderingError.Refusal(.unfit, at: step.code.function, stating: "The step follows a field, which an effect reads and a program over a texture does not")] : []
        (reads, refusals) = ([], record.refusals + refused)
        bytes = record.bytes + Data(count: RecordArena.aligned(record.bytes.count) - record.bytes.count)
    }

    public init<Record: ColorRecord & BitwiseCopyable>(_ record: Record, attaching handles: [(WritableKeyPath<Record, shading_texture_table>, (any MTLTexture)?)] = []) {
        self.init(Record.code, record, reading: handles.map { member, texture in (member, texture) })
    }
}

public struct ImageColorProgram: Sendable {
    private let bytes: Data
    private let textures: [imaging_color_texture]
    private let reads: [any MTLTexture]
    private let count: Int
    private let alpha: (given: shading_color_alpha, taken: shading_color_alpha)

    public init(_ steps: [ImageColorStep], alpha: shading_color_alpha = .premultiplied, outputAlpha: shading_color_alpha? = nil) throws(RenderingError) {
        try RenderingError.require(none: steps.flatMap(\.refusals))
        let starts = steps.reductions(0) { start, step in start + step.bytes.count }
        let placed = zip(starts, steps).flatMap { start, step in step.reads.map { read in (offset: start + read.offset, texture: read.texture) } }
        textures = placed.map { place, texture in imaging_color_texture(offset: UInt32(place), solid: texture.textureType == .type3D ? 1 : 0) }
        reads = placed.map(\.texture)
        bytes = steps.reduce(into: Data()) { bytes, step in bytes += step.bytes }
        (count, self.alpha) = (steps.count, (alpha, outputAlpha ?? alpha))
    }

    public func plan(
        of picture: any MTLTexture, origin: shading_kernel_origin = .init(), in whole: shading_kernel_origin = .init(), into shown: any MTLTexture
    ) throws(RenderingError) -> Pass.Plan {
        let slices = shown.textureType == .type2DArray ? shown.arrayLength : 0
        try ImageGPU.match([], shown, sampling: [picture], type: slices > 0 ? .type2DArray : .type2D)
        try RenderingError.requireDisjoint(reads, from: shown)
        let named = try imaging_color_role.textures.numbering(reads, limit: Int(imaging_color_program_limit.textures.rawValue)).merging([.picture: picture]) { _, picture in picture }
        let isDrawn = !shown.usage.contains(.shaderWrite)
        let extent = (UInt32(picture.width), UInt32(picture.height), slices > 0 ? UInt32(picture.arrayLength) : 0)
        return Pass.Plan(size: SIMD2(shown.width, shown.height), reading: named.mapValues { .texture($0) }, writing: [.shown: .texture(shown)], library: .imaging) {
            [bytes, textures, count, alpha] request, storage, size, refusal in
            let arena = RecordArena()
            let work = unsafe imaging_color_work(
                steps: arena.copy(bytes), bytes: bytes.count, functions: nil, textures: arena.list(textures), step_count: UInt32(clamping: count), texture_count: UInt32(textures.count),
                given: alpha.given, taken: alpha.taken, drawn: isDrawn ? 1 : 0, slices: UInt32(slices), extent: extent, left: 0, top: 0, width: 0, height: 0, part: .init(origin: origin, whole: whole))
            return withExtendedLifetime(arena) { withUnsafePointer(to: work) { work in unsafe imaging_color_plan(work, request, storage, size, refusal) } }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ImageColorStep {
    public static let premultiply = Self(.premultiplied, ())
    public static let unpremultiply = Self(.unpremultiplied, ())
    public static let opaque = Self(.opaque, ())
    public static let normals = Self(.normals, ())

    public static func depth(_ coding: shading_camera_depth) throws(RenderingError) -> Self {
        try RenderingError.require(coding.scale.isFinite && coding.scale != 0 && coding.offset.isFinite && !coding.empty.isNaN, .parameters)
        return Self(.depth, coding)
    }

    public static func depth(metersPerUnit scale: Float) throws(RenderingError) -> Self { try depth(shading_camera_depth(scale: scale, offset: 0, empty: .infinity, reciprocal: 0)) }

    public static func cube(
        _ volume: any MTLTexture, minimum: SIMD3<Float> = .zero, maximum: SIMD3<Float> = .one, interpolation: imaging_lut_interpolation = .tetrahedral, keepingTone tone: Float = 0,
        color: Float = 0, extended: Bool = true, in space: imaging_working_space = .display
    ) throws(RenderingError) -> Self {
        try RenderingError.require(volume.textureType == .type3D && volume.height == volume.width && volume.depth == volume.width, .textureType(.type3D))
        let record = imaging_cube(size: volume.width, minimum: minimum, maximum: maximum, interpolation: interpolation, keptTone: tone, keptColor: color, isExtended: extended)
        return Self(.cube, record, reading: [(\.volume, volume)], in: space)
    }

    public static func halftone(_ screens: ImagePrint.Screens, corner: SIMD2<Float>? = nil) -> Self { screens.step(at: corner) }

    internal static func stored(as color: imaging_present_color) -> Self { Self(.present_step, color) }
}

// --- [RECORDS]

extension imaging_photoreceptor: ColorRecord { public static let code = imaging_color_step_code.photoreceptor }
extension imaging_matte: ColorRecord { public static let code = imaging_color_step_code.matte }
extension imaging_edge_source: ColorRecord { public static let code = imaging_color_step_code.edge_source }
extension imaging_world_position: ColorRecord { public static let code = imaging_color_step_code.world_position }
extension imaging_difference_settings: ColorRecord { public static let code = imaging_color_step_code.difference_shown }
extension imaging_overlay: ColorRecord { public static let code = imaging_color_step_code.overlaid }
extension imaging_density_picture: ColorRecord { public static let code = imaging_color_step_code.density_step }
extension imaging_picture_grain: ColorRecord { public static let code = imaging_color_step_code.picture_grain }
