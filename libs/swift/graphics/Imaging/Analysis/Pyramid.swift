internal import Encoding
public import ImagingLayout
@unsafe @preconcurrency public import Metal
public import Rendering
public import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

public struct MipPyramid: Sendable {
    public let texture: any MTLTexture
    public let levels: [any MTLTexture]

    public init(_ texture: any MTLTexture, slice: Int = 0) throws(RenderingError) {
        try RenderingError.require((0..<texture.sliceCount).contains(slice), .region)
        try RenderingError.require([MTLTextureType.type2D, .type2DArray, .typeCube, .typeCubeArray].contains(texture.textureType), .textureType(.type2D))
        self.texture = texture
        levels =
            try texture.textureType == .type2D && texture.mipmapLevelCount == 1
            ? [texture]
            : (0..<texture.mipmapLevelCount).map { level throws(RenderingError) in
                let view = texture.makeTextureView(pixelFormat: texture.pixelFormat, textureType: .type2D, levels: level..<(level + 1), slices: slice..<(slice + 1))
                return try RenderingError.require(view, or: .unavailable(.texture(width: max(1, texture.width >> level), height: max(1, texture.height >> level))))
            }
    }

    public init(width: Int, height: Int, pixelFormat: MTLPixelFormat, levels: Int = .max, on device: any MTLDevice) throws(RenderingError) {
        try self.init(device.texture(Self.descriptor(width: width, height: height, pixelFormat: pixelFormat, levels: levels), label: "Pyramid"))
    }

    public init(width: Int, height: Int, pixelFormat: MTLPixelFormat, levels: Int = .max, in graph: inout PassGraph) throws(RenderingError) {
        try self.init(graph.texture(Self.descriptor(width: width, height: height, pixelFormat: pixelFormat, levels: levels), label: "Pyramid"))
    }

    public static func levelCount(width: Int, height: Int) -> Int { max(1, Int.bitWidth - max(width, height).leadingZeroBitCount) }

    public func passes(reducing reduction: imaging_pyramid_reduction = .mean, from base: (any MTLTexture) throws(RenderingError) -> Pass) throws(RenderingError) -> [Pass] {
        try [base(levels[0])] + reductions(by: reduction)
    }

    package func reductions(by reduction: imaging_pyramid_reduction = .mean) throws(RenderingError) -> [Pass] {
        try levels.count > 1 ? Self.passes(of: levels[0], into: [nil] + levels.dropFirst().map(Optional.some), reduction: reduction) : []
    }

    public static func passes(
        of source: any MTLTexture, region: shading_sample_region = .init(), into levels: [(any MTLTexture)?], reduction: imaging_pyramid_reduction = .mean, reading: imaging_pyramid_reading = .picture,
        restraint: Float = 0
    ) throws(RenderingError) -> [Pass] {
        let writing = try imaging_pyramid_role.level.numbering(levels, limit: Int(imaging_pyramid_level_slots))
        let holdsHalves = levels.contains { level in level?.pixelFormat.layout.component == .half }
        let record = imaging_pyramid(reduction: reduction, reading: reading, restraint: restraint, ceiling: holdsHalves ? Float(Float16.greatestFiniteMagnitude) : 0, region: region)
        return [.plan(Pass.Plan(unsafe imaging_pyramid_plan, record, size: source.extent, sampling: [.picture: source], writing: writing))]
    }

    private static func descriptor(width: Int, height: Int, pixelFormat: MTLPixelFormat, levels: Int) throws(RenderingError) -> MTLTextureDescriptor {
        try RenderingError.require(width > 0 && height > 0 && levels > 0, .parameters)
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: pixelFormat, width: width, height: height, mipmapped: false)
        descriptor.mipmapLevelCount = min(levels, levelCount(width: width, height: height))
        descriptor.usage = [.shaderRead, .shaderWrite]
        descriptor.storageMode = .private
        return descriptor
    }
}
