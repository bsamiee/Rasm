public import ImagingLayout
@unsafe @preconcurrency public import Metal
public import Rendering

// --- [TYPES] ---------------------------------------------------------------------------

public enum PyramidReduction: Sendable {
    case average
    case minimum
    case maximum
    case range

    fileprivate var code: Pyramid_reduction {
        switch self {
        case .average: .pyramid_reduction_mean
        case .minimum: .pyramid_reduction_least
        case .maximum: .pyramid_reduction_greatest
        case .range: .pyramid_reduction_range
        }
    }
}

public struct MipPyramid: Sendable {
    public let texture: any MTLTexture
    public let levels: [any MTLTexture]

    public init(_ texture: any MTLTexture) throws(RenderingError) {
        self.texture = texture
        levels = try (0..<texture.mipmapLevelCount).map { level throws(RenderingError) in
            switch texture.makeTextureView(pixelFormat: texture.pixelFormat, textureType: .type2D, levels: level..<(level + 1), slices: 0..<1) {
            case let view?: return view
            case nil: throw .unavailable(.texture(width: max(1, texture.width >> level), height: max(1, texture.height >> level)))
            }
        }
    }

    public init(width: Int, height: Int, pixelFormat: MTLPixelFormat, levels: Int = .max, on device: any MTLDevice) throws(RenderingError) {
        try self.init(device.texture(Self.descriptor(width: width, height: height, pixelFormat: pixelFormat, levels: levels), label: "Pyramid"))
    }

    public init(width: Int, height: Int, pixelFormat: MTLPixelFormat, levels: Int = .max, in graph: inout PassGraph) throws(RenderingError) {
        try self.init(graph.texture(Self.descriptor(width: width, height: height, pixelFormat: pixelFormat, levels: levels), label: "Pyramid"))
    }

    public static func levelCount(width: Int, height: Int) -> Int { max(1, Int.bitWidth - max(width, height).leadingZeroBitCount) }

    public func passes(reducing reduction: PyramidReduction = .average, from base: (any MTLTexture) throws(RenderingError) -> Pass) throws(RenderingError) -> [Pass] {
        let coarser: [(any MTLTexture)?] = [nil] + levels.dropFirst().map(Optional.some)
        let reductions = levels.count > 1 ? try ImagePyramid.passes(of: levels[0], into: coarser, reduction: reduction) : []
        return try [base(levels[0])] + reductions
    }

    private static func descriptor(width: Int, height: Int, pixelFormat: MTLPixelFormat, levels: Int) -> MTLTextureDescriptor {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: pixelFormat, width: width, height: height, mipmapped: false)
        descriptor.mipmapLevelCount = min(max(levels, 1), levelCount(width: width, height: height))
        descriptor.usage = [.shaderRead, .shaderWrite]
        descriptor.storageMode = .private
        return descriptor
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public enum ImagePyramid: Sendable {
    package static let slots = Int(pyramid_level_slots)

    public static func passes(
        of source: any MTLTexture, region: MTLRegion? = nil, into levels: [(any MTLTexture)?], reduction: PyramidReduction, reading: Pyramid_reading = .pyramid_reading_picture, restraint: Float = 0,
        by kernel: (name: String, library: Pass.Library, settings: Pass.Argument?)? = nil
    ) throws(RenderingError) -> [Pass] {
        let (origin, size) = region.map { ($0.origin, $0.size) } ?? (MTLOrigin(), MTLSize(width: source.width, height: source.height, depth: 1))
        let spans = [(origin.x, size.width, source.width), (origin.y, size.height, source.height)]
        let fits = spans.allSatisfy { first, length, side in first >= 0 && length > 0 && length <= side - first }
        try RenderingError.require(fits && levels.count <= slots && (region == nil || kernel == nil) && restraint.isFinite && restraint >= 0, .parameters)
        let (threads, tileLevels) = (Int(pyramid_tile_threads), UInt32(pyramid_tile_levels))
        let (width, height) = (UInt32(size.width), UInt32(size.height))
        let tiles = MTLSize(width: Int(pyramid_level_side(width, tileLevels)), height: Int(pyramid_level_side(height, tileLevels)), depth: 1)
        let scratch = try source.device.buffer(of: UInt8.self, count: Int(pyramid_scratch_bytes(width, height)), label: "Rendering.Pyramid")
        let holdsHalves = levels.contains { [.r16Float, .rg16Float, .rgba16Float].contains($0?.pixelFormat) }
        let record = Imaging_pyramid(
            reduction: reduction.code, reading: reading, restraint: restraint, ceiling: holdsHalves ? Float(Float16.greatestFiniteMagnitude) : 0,
            origin: .init(x: UInt32(origin.x), y: UInt32(origin.y)), extent: .init(x: width, y: height))
        let bindings = Pass.bindings(buffers: [kernel.map { $0.settings } ?? .value(record), nil, .buffer(scratch)]).merging([
            .texture(0): .textures(levels + repeatElement(nil, count: slots - levels.count)), .texture(slots): .texture(source), .threadgroupMemory(0): .threadgroupMemory(Int(pyramid_tile_bytes()))
        ]) { _, bound in bound }
        return [
            Pass.fill(scratch, range: 0..<MemoryLayout<Pyramid_scratch>.stride, value: 0),
            Pass(
                kernel?.name ?? "imaging_pyramid", bindings: bindings, library: kernel?.library ?? .imaging,
                grid: .threadgroups(tiles, threadsPerThreadgroup: MTLSize(width: threads, height: threads, depth: 1)))
        ]
    }

    static func level(_ level: Int, of source: any MTLTexture, reduction: PyramidReduction, format: MTLPixelFormat) throws(RenderingError) -> (passes: [Pass], texture: any MTLTexture) {
        let reduced = try ImageGPU.surface(source, width: max(1, source.width >> level), height: max(1, source.height >> level), format: format)
        let levels: [(any MTLTexture)?] = Array(repeating: nil, count: level) + [reduced]
        return (try passes(of: source, into: levels, reduction: reduction), reduced)
    }

    package static func least(in source: any MTLTexture) throws(RenderingError) -> (passes: [Pass], texture: any MTLTexture) {
        let last = Int.bitWidth - 1 - max(source.width, source.height).leadingZeroBitCount
        return last == 0 ? ([], source) : try level(last, of: source, reduction: .minimum, format: .r32Float)
    }
}

extension MTLPixelFormat { package var isDepth: Bool { [.depth16Unorm, .depth32Float, .depth32Float_stencil8].contains(self) } }
