internal import Algorithms
public import ImagingLayout
@unsafe @preconcurrency public import Metal
public import Rendering
public import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

// --- [RECORDS]

struct ImageRecord: Sendable {
    let bytes: [UInt8]
    let reads: [any MTLTexture]

    init(followedBy records: [Self] = []) { self.init((), followedBy: records) }

    init<T: BitwiseCopyable>(packing values: [T]) {
        self.bytes = values.withUnsafeBytes { unsafe Array($0) }
        self.reads = []
    }

    init<T: BitwiseCopyable>(
        _ parameters: T, attaching resources: [(WritableKeyPath<T, metal_table_texture>, (any MTLTexture)?)] = [], reading held: [any MTLTexture] = [], prefixed: Bool = true,
        followedBy records: [Self] = []
    ) {
        let alignment = MemoryLayout<metal_step_header>.stride
        let padding = (alignment - MemoryLayout<T>.size % alignment) % alignment
        let stride = records.reduce((prefixed ? alignment : 0) + MemoryLayout<T>.size + padding) { total, record in total + record.bytes.count }
        var bytes: [UInt8] = prefixed ? withUnsafeBytes(of: metal_step_header(stride: UInt32(stride), reserved: (0, 0, 0))) { header in unsafe Array(header) } : []
        bytes.reserveCapacity(stride)
        withUnsafeBytes(of: Pass.attach(parameters, resources)) { payload in unsafe bytes.append(contentsOf: payload) }
        bytes.append(contentsOf: repeatElement(0, count: padding))
        bytes.append(contentsOf: records.lazy.flatMap(\.bytes))
        self.bytes = bytes
        reads = resources.compactMap(\.1) + held + records.lazy.flatMap(\.reads)
    }

    init(_ step: ColorStep, on device: any MTLDevice) throws(RenderingError) {
        let alone = try step.standalone().bytes
        let textures = try step.tables.filter { held in held.table != .empty }.map { held throws(RenderingError) in
            (place: MemoryLayout<imaging_color_step>.stride + held.place, texture: try ImageGPU.table(held.table.texels, on: device, rowWidth: held.table.width))
        }
        bytes = textures.reduce(into: Array(alone) + repeatElement(0, count: RecordArena.aligned(alone.count) - alone.count)) { bytes, held in
            withUnsafeBytes(of: metal_table_texture(handle: held.texture.gpuResourceID._impl)) { handle in unsafe bytes.replaceSubrange(held.place..<(held.place + handle.count), with: handle) }
        }
        reads = textures.map(\.texture)
    }
}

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
    fileprivate let record: ImageRecord
    fileprivate let alpha: (input: metal_pixel_alpha, output: metal_pixel_alpha)

    private init(_ function: String, _ record: ImageRecord = ImageRecord(), alpha: (input: metal_pixel_alpha, output: metal_pixel_alpha) = (.straight, .straight)) {
        (self.function, self.record, self.alpha) = (function, record, alpha)
    }
}

public struct ImageColorProgram: Sendable {
    private let pipeline: any MTLComputePipelineState
    private let reads: [any MTLTexture]
    private let buffers: [Pass.Argument?]

    public init(_ steps: [ImageColorStep], using renderer: Renderer, alpha: metal_pixel_alpha = .premultiplied, outputAlpha: metal_pixel_alpha? = nil) async throws(RenderingError) {
        let encoded = Self.convertingAlpha(in: steps, from: alpha, to: outputAlpha ?? alpha)
        try self.init(encoded, linked: try await renderer.pipelineLibrary(bundle: .imaging).pipeline(for: Self.request(calling: encoded)), on: renderer.device)
    }

    public init(prepared steps: [ImageColorStep], using renderer: Renderer, alpha: metal_pixel_alpha = .premultiplied, outputAlpha: metal_pixel_alpha? = nil) throws(RenderingError) {
        let encoded = Self.convertingAlpha(in: steps, from: alpha, to: outputAlpha ?? alpha)
        try self.init(encoded, linked: renderer.pipelineLibrary(bundle: .imaging).prepared(Self.request(calling: encoded)), on: renderer.device)
    }

    private init(_ encoded: [ImageColorStep], linked: any MTLComputePipelineState, on device: any MTLDevice) throws(RenderingError) {
        let inputs = Array(encoded.lazy.flatMap(\.record.reads).uniqued(on: { ObjectIdentifier($0) }))
        try RenderingError.require(inputs.allSatisfy { texture in texture.device === device }, .sameDevice)
        let records = try device.buffer(copying: encoded.flatMap(\.record.bytes).span)
        let accesses = inputs.map { PassResourceUsage(resource: $0, access: .read(stages: .dispatch)) }
        pipeline = linked
        reads = inputs
        buffers = [.buffer(records, accesses: accesses)]
    }

    private static func convertingAlpha(in steps: [ImageColorStep], from input: metal_pixel_alpha, to output: metal_pixel_alpha) -> [ImageColorStep] {
        let previous = chain(CollectionOfOne(input), steps.lazy.map(\.alpha.output))
        let following = chain(steps.lazy.map(Optional.some), CollectionOfOne(nil))
        return zip(previous, following).flatMap { from, step -> [ImageColorStep] in
            let to = step?.alpha.input ?? output
            let conversion: ImageColorStep? = from == to ? nil : to == .straight ? .unpremultiply : .premultiply
            return [conversion, step].compactMap(\.self)
        }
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
    public static let premultiply = Self("premultiply", alpha: (.straight, .premultiplied))
    public static let unpremultiply = Self("unpremultiply", alpha: (.premultiplied, .straight))
    public static let opaque = Self("opaque")

    public init(_ step: ColorStep, on device: any MTLDevice) throws(RenderingError) { 
        let alpha = imaging_color_step_alpha(step.code)
        try self.init(step.code.function, ImageRecord(step, on: device), alpha: (alpha, alpha))
    }

    public init<Record: ColorRecord & BitwiseCopyable>(_ record: Record, attaching handles: [(WritableKeyPath<Record, metal_table_texture>, (any MTLTexture)?)] = []) {
        self.init(Record.function, ImageRecord(record, attaching: handles), alpha: (Record.alpha, Record.alpha))
    }

    public static func aces(_ tables: ImageAcesTables, inverse: Bool = false) -> Self {
        Self(Aces_parameters(tables: .init(), rendering: tables.rendering, inverted: inverse ? 1 : 0), attaching: [(\.tables, tables.texture)])
    }

    public static func cube(_ volume: any MTLTexture, _ record: Cube_parameters) throws(RenderingError) -> Self {
        try RenderingError.require(volume.textureType == .type3D, .textureType(.type3D))
        try RenderingError.require([volume.width, volume.height, volume.depth].allSatisfy { side in side == Int(record.size) }, .matchingExtent)
        return Self(Cube_parameters.function, ImageRecord(record.with { cube in cube.volume = .init(handle: volume.gpuResourceID._impl) }, reading: [volume]))
    }

    public static func halftone(_ screens: ImagePrint.Screens, corner: SIMD2<Float>? = nil) -> Self { Self("halftone", screens.record(at: corner)) }

    public static func shapeVignette(_ record: Shape_vignette, by shape: ImageDistanceProgram, color: any MTLTexture) -> Self {
        var program = record
        program.program = shape.layout
        return Self("shape_vignette", ImageRecord(program, attaching: [(\.color, color)], followedBy: shape.steps), alpha: (.premultiplied, .premultiplied))
    }
}

// --- [RECORDS]

extension Photoreceptor_parameters: ColorRecord { public static let function = "photoreceptor" }
extension Aces_parameters: ColorRecord { public static let function = "aces" }
extension Matte_parameters: ColorRecord { public static let function = "matte" }
extension imaging_edge_source: ColorRecord { public static let function = "imaging_edge_source" }
extension World_position_parameters: ColorRecord { public static let function = "world_position" }
extension Defocus_radius: ColorRecord { public static let function = "defocus_radius" }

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

extension Bright_pass_parameters: ColorRecord {
    public static let function = "bright_pass"
    public static let alpha = metal_pixel_alpha.premultiplied
}

extension Picture_grain: ColorRecord {
    public static let function = "picture_grain"
    public static let alpha = metal_pixel_alpha.premultiplied
}
