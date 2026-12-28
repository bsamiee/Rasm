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
        of source: any MTLTexture, region: MTLRegion? = nil, into levels: [(any MTLTexture)?], reduction: PyramidReduction, reading: Pyramid_reading = .pyramid_reading_picture, restraint: Float = 0
    ) throws(RenderingError) -> [Pass] {
        let (origin, size) = region.map { ($0.origin, $0.size) } ?? (MTLOrigin(), MTLSize())
        try RenderingError.require(levels.count <= slots && [origin.x, origin.y, size.width, size.height].allSatisfy { $0 >= 0 }, .parameters)
        let holdsHalves = levels.contains { [.r16Float, .rg16Float, .rgba16Float].contains($0?.pixelFormat) }
        let record = Imaging_pyramid(
            reduction: reduction.code, reading: reading, restraint: restraint, ceiling: holdsHalves ? Float(Float16.greatestFiniteMagnitude) : 0,
            origin: .init(x: UInt32(origin.x), y: UInt32(origin.y)), extent: .init(x: UInt32(size.width), y: UInt32(size.height)))
        let writing: [(imaging_pyramid_role, Pass.Plan.Resource)] = levels.enumerated().compactMap { level, texture in
            imaging_pyramid_role(rawValue: imaging_pyramid_role.level.rawValue + UInt32(level)).flatMap { role in texture.map { (role, .texture($0)) } }
        }
        return [
            .plan(
                Pass.Plan(
                    imaging_pyramid_plan, record, size: SIMD2(source.width, source.height), reading: [.picture: .texture(source)], writing: .init(uniqueKeysWithValues: writing),
                    library: .imaging))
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
