internal import Algorithms
internal import Foundation
public import ImagingLayout
@unsafe @preconcurrency public import Metal
public import Rendering
public import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

// --- [RECORDS]

public protocol ColorRecord: ImageKernel { static var code: imaging_color_step_code { get } }

extension ColorRecord { public static var function: String { code.function } }

// --- [PROGRAMS]

public struct ImageColorStep: Sendable {
    fileprivate let bytes: Data
    fileprivate let reads: [(offset: Int, texture: any MTLTexture)]
    fileprivate let refusals: [RenderingError.Refusal]

    public init(_ step: ColorStep) { self.init(step, reading: [], refusing: []) }

    public init<Record: ColorRecord & BitwiseCopyable>(_ record: Record, attaching handles: [(WritableKeyPath<Record, shading_texture_table>, (any MTLTexture)?)] = []) {
        self.init(Record.code, record, reading: handles.map { member, texture in (member, texture) })
    }

    init<Record: BitwiseCopyable>(
        _ code: imaging_color_step_code, _ record: Record, rows: RecordRows = RecordRows(), reading held: [(PartialKeyPath<Record>, (any MTLTexture)?)] = [], in space: imaging_working_space = .stored
    ) {
        let head = MemoryLayout<imaging_color_step>.stride
        let given = held.compactMap { member, texture in texture.map { texture in (place: MemoryLayout<Record>.place(of: member), texture: texture) } }
        let reads = given.compactMap { read -> (offset: Int, texture: any MTLTexture)? in read.place.map { place in (head + place, read.texture) } }
        let lost = reads.count == given.count ? [] : [RenderingError.Refusal(.unfit, at: code.function, stating: "A picture is bound to a member this record does not store")]
        self.init(ColorStep(code, in: space, AuthoredRecord(record).followed(by: rows)), reading: reads, refusing: lost)
    }

    private init(_ step: ColorStep, reading: [(offset: Int, texture: any MTLTexture)], refusing lost: [RenderingError.Refusal]) {
        let record = step.authored
        let follows = !record.members.isEmpty
        let refused = follows ? [RenderingError.Refusal(.unfit, at: step.code.function, stating: "The step follows a field, which an effect reads and a program over a texture does not")] : []
        (reads, refusals) = (reading, record.refusals + refused + lost)
        bytes = record.bytes + Data(count: RecordArena.aligned(record.bytes.count) - record.bytes.count)
    }
}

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
        _ volume: any MTLTexture, minimum: SIMD3<Float> = .zero, maximum: SIMD3<Float> = .one, interpolation: imaging_lut_interpolation = .tetrahedral, keepingTone tone: Float = 0, color: Float = 0,
        extended: Bool = true, in space: imaging_working_space = .display
    ) throws(RenderingError) -> Self {
        try RenderingError.require(volume.textureType == .type3D && volume.height == volume.width && volume.depth == volume.width, .textureType(.type3D))
        try RenderingError.require(ColorCube.isDomain(minimum, maximum), .parameters)
        let record = imaging_cube(size: volume.width, minimum: minimum, maximum: maximum, interpolation: interpolation, keptTone: tone, keptColor: color, isExtended: extended)
        return Self(.cube, record, reading: [(\.volume, volume)], in: space)
    }

    public static func halftone(_ screens: ImagePrint.Screens, corner: SIMD2<Float>? = nil) -> Self { screens.step(at: corner) }

    static func stored(as color: imaging_present_color) -> Self { Self(.present_step, color) }
}

public struct ImageColorProgram: Sendable {
    private let bytes: Data
    private let textures: [imaging_color_texture]
    private let reads: [any MTLTexture]
    private let count: Int
    private let alpha: (given: shading_color_alpha, taken: shading_color_alpha)

    public init(_ steps: [ImageColorStep], alpha: shading_color_alpha = .premultiplied, outputAlpha: shading_color_alpha? = nil) throws(RenderingError) {
        let most = Int(imaging_color_program_limit.steps.rawValue)
        try RenderingError.require(steps.count <= most, .capacity(steps.count, limit: most))
        try RenderingError.require(none: steps.flatMap(\.refusals))
        let starts = steps.reductions(0) { start, step in start + step.bytes.count }
        let length = starts.last ?? 0
        try RenderingError.require(length <= Int(UInt32.max), .capacity(length, limit: Int(UInt32.max)))
        let placed = zip(starts, steps).flatMap { start, step in step.reads.map { read in (offset: start + read.offset, texture: read.texture) } }
        textures = placed.map { place, texture in imaging_color_texture(offset: UInt32(place), solid: texture.textureType == .type3D ? 1 : 0) }
        reads = placed.map(\.texture)
        bytes = steps.reduce(into: Data(capacity: length)) { bytes, step in bytes += step.bytes }
        (count, self.alpha) = (steps.count, (alpha, outputAlpha ?? alpha))
    }

    public func plan(of picture: any MTLTexture, origin: shading_kernel_origin = .init(), in whole: shading_kernel_origin = .init(), into shown: any MTLTexture) throws(RenderingError) -> Pass.Plan {
        let slices = shown.textureType == .type2DArray ? shown.arrayLength : 0
        try RenderingError.requireCompatible([picture], shown, type: slices > 0 ? .type2DArray : .type2D)
        try RenderingError.requireDisjoint([picture] + reads, from: shown)
        let named = try imaging_color_role.textures.resources(following: reads, beside: [.picture: picture], limit: Int(imaging_color_program_limit.textures.rawValue))
        let isDrawn = !shown.usage.contains(.shaderWrite)
        let extent = (UInt32(picture.width), UInt32(picture.height), slices > 0 ? UInt32(picture.arrayLength) : 0)
        return Pass.Plan(reading: named, writing: [.shown: .texture(shown)], library: .imaging) { [bytes, textures, count, alpha] request, storage, size, refusal in
            unsafe bytes.withUnsafeBytes { bytes in
                textures.withUnsafeBufferPointer { textures in
                    let work = unsafe imaging_color_work(
                        steps: bytes.baseAddress, bytes: bytes.count, functions: nil, textures: textures.baseAddress, step_count: UInt32(count), texture_count: UInt32(textures.count),
                        given: alpha.given, taken: alpha.taken, drawn: isDrawn ? 1 : 0, slices: UInt32(slices), extent: extent, left: 0, top: 0, width: 0, height: 0,
                        part: .init(origin: origin, whole: whole))
                    return withUnsafePointer(to: work) { work in unsafe imaging_color_plan(work, request, storage, size, refusal) }
                }
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension imaging_photoreceptor: ColorRecord { public static let code = imaging_color_step_code.photoreceptor }
extension imaging_matte: ColorRecord { public static let code = imaging_color_step_code.matte }
extension imaging_edge_source: ColorRecord { public static let code = imaging_color_step_code.edge_source }
extension imaging_world_position: ColorRecord { public static let code = imaging_color_step_code.world_position }
extension imaging_difference_settings: ColorRecord { public static let code = imaging_color_step_code.difference_shown }
extension imaging_overlay: ColorRecord { public static let code = imaging_color_step_code.overlaid }
extension imaging_density_picture: ColorRecord { public static let code = imaging_color_step_code.density_step }
extension imaging_picture_grain: ColorRecord { public static let code = imaging_color_step_code.picture_grain }
