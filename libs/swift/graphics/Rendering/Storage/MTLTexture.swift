@unsafe @preconcurrency package import Metal
internal import ShadingLayout

// --- [OPERATIONS] ----------------------------------------------------------------------

extension MTLTexture {
    package var extent: SIMD2<Int> { SIMD2(width, height) }

    package func allows(_ usage: MTLTextureUsage) -> Bool {
        storageMode != .memoryless && (usage == .renderTarget || !isFramebufferOnly) && (self.usage == .unknown || self.usage.isSuperset(of: usage))
    }

    package func rgba32FloatTexels(slice: Int = 0, level: Int = 0) throws(RenderingError) -> [SIMD4<Float>] {
        try RenderingError.require(pixelFormat == .rgba32Float, .pixelFormat(.rgba32Float))
        return try texels(SIMD4<Float>.self, slice: slice, level: level)
    }

    package func texels<Sample: BitwiseCopyable>(_: Sample.Type, slice: Int = 0, level: Int = 0) throws(RenderingError) -> [Sample] {
        let block = imaging_pixel_layout(format: pixelFormat, options: []).block
        try RenderingError.require(storageMode == .shared, .storageMode(.shared))
        try RenderingError.require(block.width == 1 && block.height == 1 && block.bytes == MemoryLayout<Sample>.stride, .pixelFormat(pixelFormat))
        try RenderingError.require(0..<mipmapLevelCount ~= level && 0..<sliceCount ~= slice, .region)
        let (width, height, depth) = (max(1, self.width >> level), max(1, self.height >> level), max(1, self.depth >> level))
        let bytesPerRow = width * MemoryLayout<Sample>.stride
        let bytesPerImage = textureType == .type3D ? bytesPerRow * height : 0
        return unsafe Array(unsafeUninitializedCapacity: width * height * depth) { texels, count in
            let region = MTLRegionMake3D(0, 0, 0, width, height, depth)
            unsafe getBytes(texels.baseAddress.unsafelyUnwrapped, bytesPerRow: bytesPerRow, bytesPerImage: bytesPerImage, from: region, mipmapLevel: level, slice: slice)
            count = texels.count
        }
    }
}

extension MTLTextureDescriptor {
    package static func plane(_ format: MTLPixelFormat, over size: SIMD2<Int>, usage: MTLTextureUsage = [.shaderRead, .shaderWrite]) -> sending MTLTextureDescriptor {
        let descriptor = MTLTextureDescriptor()
        (descriptor.pixelFormat, descriptor.width, descriptor.height) = (format, size.x, size.y)
        (descriptor.usage, descriptor.storageMode) = (usage, .private)
        return descriptor
    }
}

extension MTLBuffer {
    package func region(offset: Int, length: Int? = nil) throws(RenderingError) -> Range<Int> {
        try RenderingError.require(0...self.length ~= offset && 0...(self.length - offset) ~= length ?? 0, .region)
        return offset..<(length.map { length in offset + length } ?? self.length)
    }
}
