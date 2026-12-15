internal import ImagingLayout
package import Metal
package import Testing

// --- [OPERATIONS] ----------------------------------------------------------------------

extension MTLDevice {
    package func makeTexture(
        width: Int, height: Int, pixelFormat: MTLPixelFormat = .rgba8Unorm, usage: MTLTextureUsage = [.shaderRead, .shaderWrite, .renderTarget], storageMode: MTLStorageMode = .shared,
        sourceLocation: SourceLocation = #Testing::sourceLocation
    ) throws -> any MTLTexture {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: pixelFormat, width: width, height: height, mipmapped: false)
        descriptor.storageMode = storageMode
        descriptor.usage = usage
        return try #require(makeTexture(descriptor: descriptor), sourceLocation: sourceLocation)
    }

    package func makeTexture<Pixel: BitwiseCopyable>(
        width: Int, height: Int, pixelFormat: MTLPixelFormat = .rgba8Unorm, usage: MTLTextureUsage = .shaderRead, sourceLocation: SourceLocation = #Testing::sourceLocation,
        texel: (_ x: Int, _ y: Int) -> Pixel
    ) throws -> any MTLTexture {
        let texture = try makeTexture(width: width, height: height, pixelFormat: pixelFormat, usage: usage, sourceLocation: sourceLocation)
        let block = PixelLayout(format: pixelFormat, options: []).block
        try #require(block.width == 1 && block.height == 1 && block.bytes == MemoryLayout<Pixel>.stride, sourceLocation: sourceLocation)
        (0..<(width * height)).map { texel($0 % width, $0 / width) }.withUnsafeBytes { data in
            unsafe texture.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0, withBytes: data.baseAddress.unsafelyUnwrapped, bytesPerRow: width * block.bytes)
        }
        return texture
    }
}

extension MTLTexture {
    package func texel<Pixel: SIMD & BitwiseCopyable>(_ x: Int, _ y: Int, as type: Pixel.Type = SIMD4<UInt8>.self, sourceLocation: SourceLocation = #Testing::sourceLocation) throws -> Pixel {
        try texels(in: MTLRegionMake2D(x, y, 1, 1), as: type, sourceLocation: sourceLocation)[0]
    }

    package func texels<Pixel: SIMD & BitwiseCopyable>(in region: MTLRegion? = nil, as _: Pixel.Type = SIMD4<UInt8>.self, sourceLocation: SourceLocation = #Testing::sourceLocation) throws -> [Pixel] {
        let bounds = region ?? MTLRegionMake2D(0, 0, width, height)
        let block = PixelLayout(format: pixelFormat, options: []).block
        try #require(storageMode == .shared && textureType == .type2D, sourceLocation: sourceLocation)
        try #require(block.width == 1 && block.height == 1 && block.bytes == MemoryLayout<Pixel>.stride, sourceLocation: sourceLocation)
        try #require(bounds.size.width > 0 && bounds.size.height > 0 && bounds.size.depth == 1 && bounds.origin.z == 0, sourceLocation: sourceLocation)
        try #require(bounds.origin.x >= 0 && bounds.origin.x <= width - bounds.size.width && bounds.origin.y >= 0 && bounds.origin.y <= height - bounds.size.height, sourceLocation: sourceLocation)
        return unsafe Array(unsafeUninitializedCapacity: bounds.size.width * bounds.size.height) { pixels, initialized in
            unsafe getBytes(pixels.baseAddress.unsafelyUnwrapped, bytesPerRow: bounds.size.width * block.bytes, from: bounds, mipmapLevel: 0)
            initialized = pixels.count
        }
    }
}

extension SIMD4 where Scalar == UInt8 { package func maximumDifference(from other: Self) -> UInt8 { (pointwiseMax(self, other) &- pointwiseMin(self, other)).max() } }

extension Collection where Element == any MTLBinding {
    package func expectBuffer<Layout>(_: Layout.Type, at index: Int, fields: [PartialKeyPath<Layout>] = [], sourceLocation: SourceLocation = #Testing::sourceLocation) throws {
        let reflected = first { $0.type == .buffer && $0.index == index } as? any MTLBufferBinding
        let buffer = try #require(reflected, sourceLocation: sourceLocation)
        let stride = buffer.bufferPointerType?.dataSize ?? buffer.bufferDataSize
        #expect(stride == MemoryLayout<Layout>.stride, sourceLocation: sourceLocation)
        let members = buffer.bufferStructType ?? buffer.bufferPointerType?.elementStructType()
        let offsets = try fields.map { try #require(MemoryLayout<Layout>.offset(of: $0), sourceLocation: sourceLocation) }
        let reflectedOffsets = members?.members.map(\.offset)
        #expect(fields.isEmpty || offsets == reflectedOffsets, sourceLocation: sourceLocation)
    }
}
