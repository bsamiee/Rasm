internal import Algorithms
@unsafe @preconcurrency internal import Metal
internal import Rendering

// --- [OPERATIONS] ----------------------------------------------------------------------

enum RasterVisualization {
    static func grid(_ width: Int, _ height: Int = 1, _ depth: Int = 1) -> MTLSize { MTLSize(width: width, height: height, depth: depth) }

    static func extent(_ texture: any MTLTexture) -> SIMD2<Float> { SIMD2(Float(texture.width), Float(texture.height)) }

    static func nonnegative(_ value: Float, fallback: Float = 0) -> Float { value.isFinite ? max(value, 0) : fallback }

    static func unit(_ value: Float) -> Float { min(nonnegative(value), 1) }

    static func scratch(on device: any MTLDevice, _ format: MTLPixelFormat, width: Int, height: Int, label: String) throws(RenderingError) -> any MTLTexture {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: width, height: height, mipmapped: false)
        descriptor.storageMode = .private
        descriptor.usage = [.shaderRead, .shaderWrite]
        return try device.texture(descriptor, label: label)
    }

    static func spans<Element>(_ rows: [[Element]]) throws(RenderingError) -> [SIMD2<UInt32>] {
        let limit = Int(UInt32.max)
        let offsets = rows.reductions(0) { offset, row in offset + row.count }
        let count = offsets.last ?? 0
        try RenderingError.require(count <= limit, .capacity(count, limit: limit))
        return offsets.adjacentPairs().map { start, end in SIMD2(UInt32(start), UInt32(end)) }
    }
}
