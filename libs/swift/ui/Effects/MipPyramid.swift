internal import Algorithms
@unsafe @preconcurrency public import Metal
public import Rendering

// --- [TYPES] ---------------------------------------------------------------------------

public struct MipPyramid: Sendable {
    public enum Reduction: UInt32, Sendable {
        case average
        case minimum
        case maximum
    }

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
        try self.init(device.texture(Self.descriptor(width: width, height: height, pixelFormat: pixelFormat, levels: levels), label: "Effects.Pyramid"))
    }

    public init(width: Int, height: Int, pixelFormat: MTLPixelFormat, levels: Int = .max, in graph: inout PassGraph) throws(RenderingError) {
        try self.init(graph.texture(Self.descriptor(width: width, height: height, pixelFormat: pixelFormat, levels: levels), label: "Effects.Pyramid"))
    }

    public static func levelCount(width: Int, height: Int) -> Int { max(1, Int.bitWidth - max(width, height).leadingZeroBitCount) }

    public func passes(reducing reduction: Reduction = .average, from base: (any MTLTexture) throws(RenderingError) -> Pass) throws(RenderingError) -> [Pass] {
        [try base(levels[0])] + levels.adjacentPairs().map { upper, lower in EffectLibrary.pass("image_pyramid", textures: [lower, upper], buffers: [.value(reduction.rawValue)]) }
    }

    private static func descriptor(width: Int, height: Int, pixelFormat: MTLPixelFormat, levels: Int) -> MTLTextureDescriptor {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: pixelFormat, width: width, height: height, mipmapped: false)
        descriptor.mipmapLevelCount = min(max(levels, 1), levelCount(width: width, height: height))
        descriptor.usage = [.shaderRead, .shaderWrite]
        descriptor.storageMode = .private
        return descriptor
    }
}
