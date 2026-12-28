internal import Algorithms
internal import Foundation
public import ImagingLayout
@unsafe @preconcurrency public import Metal
public import Rendering
public import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

// --- [RECORDS]

public protocol ColorRecord: ShaderRecord { static var alpha: metal_pixel_alpha { get } }

extension ColorRecord {
    public static var library: Pass.Library { .imaging }
    public static var alpha: metal_pixel_alpha { .straight }
}

// --- [PROGRAMS]

public struct ImageAcesTables: Sendable {
    public let texture: any MTLTexture
    public let passes: [Pass]
    fileprivate let rendering: Aces_rendering

    public init(_ rendering: Aces_rendering, on device: any MTLDevice) throws(RenderingError) {
        try RenderingError.require((1...12).contains(rendering.nominal_length), .parameters)
        self.rendering = rendering
        texture = try ImageGPU.texture(on: device, width: 362, height: 2, format: .rgba32Float, storage: .private, usage: [.shaderRead, .shaderWrite])
        passes = [ImageGPU.kernel("aces_rendering", into: texture, buffers: [.value(rendering)])]
    }
}

public struct ImageColorStep: Sendable {
    fileprivate let function: String
    fileprivate let bytes: Data
    fileprivate let reads: [any MTLTexture]
    fileprivate let alpha: (input: metal_pixel_alpha, output: metal_pixel_alpha)

    internal init<Record: BitwiseCopyable>(
        _ function: String, _ record: Record, rows: Data = Data(), attaching handles: [(WritableKeyPath<Record, metal_table_texture>, (any MTLTexture)?)] = [], reading held: [any MTLTexture] = [],
        in space: imaging_working_space = .stored, alpha: (input: metal_pixel_alpha, output: metal_pixel_alpha) = (.straight, .straight)
    ) {
        let body = AuthoredRecord(Pass.attach(record, handles)).followed(by: rows).bytes
        let padding = Data(count: RecordArena.aligned(body.count) - body.count)
        var header = imaging_color_step()
        (header.stride, header.space) = (UInt32(MemoryLayout<imaging_color_step>.stride + body.count + padding.count), space)
        (self.function, reads, self.alpha) = (function, handles.compactMap(\.1) + held, alpha)
        bytes = Data(of: [header]) + body + padding
    }

    public init(_ step: ColorStep, on device: any MTLDevice) throws(RenderingError) {
        let stated = try step.standalone().bytes
        let form = imaging_color_step_alpha(step.code)
        let textures = try step.tables.filter { held in held.table != .empty }.map { held throws(RenderingError) in
            (place: MemoryLayout<imaging_color_step>.stride + held.place, texture: try ImageGPU.table(held.table.texels, on: device, rowWidth: held.table.width))
        }
        (function, reads, alpha) = (step.code.function, textures.map(\.texture), (form, form))
        bytes = textures.reduce(into: stated + Data(count: RecordArena.aligned(stated.count) - stated.count)) { bytes, held in
            withUnsafeBytes(of: metal_table_texture(handle: held.texture.gpuResourceID._impl)) { handle in unsafe bytes.replaceSubrange(held.place..<(held.place + handle.count), with: handle) }
        }
    }

    public init<Record: ColorRecord & BitwiseCopyable>(_ record: Record, attaching handles: [(WritableKeyPath<Record, metal_table_texture>, (any MTLTexture)?)] = []) {
        self.init(Record.function, record, attaching: handles, alpha: (Record.alpha, Record.alpha))
    }
}

public struct ImageColorProgram: Sendable {
    private let pipeline: any MTLComputePipelineState
    private let reads: [any MTLTexture]
    private let buffers: [Pass.Argument?]

    public init(_ steps: [ImageColorStep], using renderer: Renderer, alpha: metal_pixel_alpha = .premultiplied, outputAlpha: metal_pixel_alpha? = nil) async throws(RenderingError) {
        let encoded = try Self.convertingAlpha(in: steps, from: alpha, to: outputAlpha ?? alpha)
        try self.init(encoded, linked: try await renderer.pipelineLibrary(bundle: .imaging).pipeline(for: Self.request(calling: encoded)), on: renderer.device)
    }

    public init(prepared steps: [ImageColorStep], using renderer: Renderer, alpha: metal_pixel_alpha = .premultiplied, outputAlpha: metal_pixel_alpha? = nil) throws(RenderingError) {
        let encoded = try Self.convertingAlpha(in: steps, from: alpha, to: outputAlpha ?? alpha)
        try self.init(encoded, linked: renderer.pipelineLibrary(bundle: .imaging).prepared(Self.request(calling: encoded)), on: renderer.device)
    }

    private init(_ encoded: [ImageColorStep], linked: any MTLComputePipelineState, on device: any MTLDevice) throws(RenderingError) {
        let inputs = Array(encoded.lazy.flatMap(\.reads).uniqued(on: { ObjectIdentifier($0) }))
        try RenderingError.require(inputs.allSatisfy { texture in texture.device === device }, .sameDevice)
        let records = try device.buffer(copying: encoded.flatMap(\.bytes).span)
        let accesses = inputs.map { PassResourceUsage(resource: $0, access: .read(stages: .dispatch)) }
        pipeline = linked
        reads = inputs
        buffers = [.buffer(records, accesses: accesses)]
    }

    private static func convertingAlpha(in steps: [ImageColorStep], from input: metal_pixel_alpha, to output: metal_pixel_alpha) throws(RenderingError) -> [ImageColorStep] {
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

    private static func request(calling steps: [ImageColorStep]) -> ComputeRequest {
        ComputeRequest("color_program", linkage: FunctionLinkage(chain: FunctionLinkage.Chain(name: "color_run", steps: steps.map(\.function), advance: "next_step", inputs: 4)))
    }

    public func passes(from source: any MTLTexture, into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        try ImageGPU.match([source], target)
        try RenderingError.requireDisjoint(reads, from: target)
        let extent = MTLSize(width: target.width, height: target.height, depth: 1)
        return [Pass(pipeline: pipeline, bindings: Pass.bindings([target, source], buffers: buffers), grid: .threads(extent))]
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ImageColorStep {
    public static let premultiply = Self("premultiply", (), alpha: (.straight, .premultiplied))
    public static let unpremultiply = Self("unpremultiply", (), alpha: (.premultiplied, .straight))
    public static let opaque = Self("opaque", ())

    public static func aces(_ tables: ImageAcesTables, inverse: Bool = false) -> Self {
        Self(Aces_parameters(tables: .init(), rendering: tables.rendering, inverted: inverse ? 1 : 0), attaching: [(\.tables, tables.texture)])
    }

    public static func cube(
        _ volume: any MTLTexture, minimum: SIMD3<Float> = .zero, maximum: SIMD3<Float> = .one, interpolation: Lut_interpolation_code = .lut_interpolation_code_tetrahedral,
        keepingTone tone: Float = 0, color: Float = 0, extended: Bool = true, in space: imaging_working_space = .display
    ) throws(RenderingError) -> Self {
        try RenderingError.require(volume.textureType == .type3D && volume.height == volume.width && volume.depth == volume.width, .textureType(.type3D))
        var record = Cube_parameters(size: volume.width, minimum: minimum, maximum: maximum, interpolation: interpolation, keptTone: tone, keptColor: color, isExtended: extended)
        record.volume = .init(handle: volume.gpuResourceID._impl)
        return Self(Cube_parameters.function, record, reading: [volume], in: space)
    }

    public static func halftone(_ screens: ImagePrint.Screens, corner: SIMD2<Float>? = nil) -> Self { screens.step(at: corner) }
}

// --- [RECORDS]

extension Photoreceptor_parameters: ColorRecord { public static let function = "photoreceptor" }
extension Aces_parameters: ColorRecord { public static let function = "aces" }
extension Matte_parameters: ColorRecord { public static let function = "matte" }
extension imaging_edge_source: ColorRecord { public static let function = "imaging_edge_source" }
extension World_position_parameters: ColorRecord { public static let function = "world_position" }

extension Difference_parameters: ColorRecord {
    public static let function = "difference"
    public static let alpha = metal_pixel_alpha.premultiplied
}

extension imaging_overlay: ColorRecord {
    public static let function = "imaging_overlaid"
    public static let alpha = metal_pixel_alpha.premultiplied
}

extension imaging_density_picture: ColorRecord {
    public static let function = "imaging_density_step"
    public static let alpha = metal_pixel_alpha.premultiplied
}

extension Picture_grain: ColorRecord {
    public static let function = "imaging_picture_grain"
    public static let alpha = metal_pixel_alpha.premultiplied
}
