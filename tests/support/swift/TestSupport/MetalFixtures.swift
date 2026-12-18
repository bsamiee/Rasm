internal import ImagingLayout
package import Metal
package import Testing

// --- [OPERATIONS] ----------------------------------------------------------------------

extension MTLDevice {
    package func makeTexture(
        width: Int, height: Int, pixelFormat: MTLPixelFormat = .rgba8Unorm, usage: MTLTextureUsage = [.shaderRead, .shaderWrite, .renderTarget], storageMode: MTLStorageMode = .shared,
        sourceLocation: SourceLocation = #Testing::sourceLocation
    ) throws -> any MTLTexture {
        try #require(width > 0 && height > 0, "Texture extent must be positive", sourceLocation: sourceLocation)
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: pixelFormat, width: width, height: height, mipmapped: false)
        descriptor.storageMode = storageMode
        descriptor.usage = usage
        return try #require(makeTexture(descriptor: descriptor), "Creating \(width) × \(height) \(pixelFormat) texture, \(storageMode), usage \(usage)", sourceLocation: sourceLocation)
    }

    package func makeTexture<Pixel: BitwiseCopyable>(
        width: Int, height: Int, pixelFormat: MTLPixelFormat = .rgba8Unorm, usage: MTLTextureUsage = .shaderRead, sourceLocation: SourceLocation = #Testing::sourceLocation,
        texel: (_ x: Int, _ y: Int) -> Pixel
    ) throws -> any MTLTexture {
        let bytesPerTexel = try texelByteCount(Pixel.self, format: pixelFormat, sourceLocation: sourceLocation)
        let texture = try makeTexture(width: width, height: height, pixelFormat: pixelFormat, usage: usage, sourceLocation: sourceLocation)
        let region = MTLRegionMake2D(0, 0, texture.width, texture.height)
        (0..<(region.size.width * region.size.height)).map { index in
            let (y, x) = index.quotientAndRemainder(dividingBy: region.size.width)
            return texel(x, y)
        }.withUnsafeBytes { data in
            unsafe texture.replace(region: region, mipmapLevel: 0, withBytes: data.baseAddress.unsafelyUnwrapped, bytesPerRow: region.size.width * bytesPerTexel)
        }
        return texture
    }
}

extension MTLTexture {
    package func texel<Pixel: SIMD & BitwiseCopyable>(
        _ x: Int, _ y: Int, mipmapLevel: Int = 0, as type: Pixel.Type = SIMD4<UInt8>.self, sourceLocation: SourceLocation = #Testing::sourceLocation
    ) throws -> Pixel {
        let (region, rowBytes) = try readback(in: MTLRegionMake2D(x, y, 1, 1), mipmapLevel: mipmapLevel, as: type, sourceLocation: sourceLocation)
        return withUnsafeTemporaryAllocation(of: type, capacity: 1) { pixel in
            unsafe getBytes(pixel.baseAddress.unsafelyUnwrapped, bytesPerRow: rowBytes, from: region, mipmapLevel: mipmapLevel)
            return unsafe pixel[0]
        }
    }

    package func texels<Pixel: SIMD & BitwiseCopyable>(
        in region: MTLRegion? = nil, mipmapLevel: Int = 0, as type: Pixel.Type = SIMD4<UInt8>.self, sourceLocation: SourceLocation = #Testing::sourceLocation
    ) throws -> [Pixel] {
        let (bounds, rowBytes) = try readback(in: region, mipmapLevel: mipmapLevel, as: type, sourceLocation: sourceLocation)
        return unsafe Array(unsafeUninitializedCapacity: bounds.size.width * bounds.size.height) { pixels, initialized in
            unsafe getBytes(pixels.baseAddress.unsafelyUnwrapped, bytesPerRow: rowBytes, from: bounds, mipmapLevel: mipmapLevel)
            initialized = pixels.count
        }
    }

    private func readback<Pixel: BitwiseCopyable>(in region: MTLRegion?, mipmapLevel: Int, as type: Pixel.Type, sourceLocation: SourceLocation) throws -> (MTLRegion, Int) {
        try #require(storageMode == .shared && textureType == .type2D && !isFramebufferOnly, "Requires a CPU-readable shared 2D texture", sourceLocation: sourceLocation)
        try #require((0..<mipmapLevelCount).contains(mipmapLevel), "Mipmap level \(mipmapLevel)", sourceLocation: sourceLocation)
        let mipWidth = max(1, width >> mipmapLevel)
        let mipHeight = max(1, height >> mipmapLevel)
        let bounds = region ?? MTLRegionMake2D(0, 0, mipWidth, mipHeight)
        let origin = bounds.origin
        let size = bounds.size
        try #require(size.width > 0 && size.height > 0 && size.depth == 1 && origin.z == 0, "Expected a nonempty 2D region", sourceLocation: sourceLocation)
        try #require(origin.x >= 0 && origin.x <= mipWidth - size.width, "Horizontal extent at mipmap level \(mipmapLevel)", sourceLocation: sourceLocation)
        try #require(origin.y >= 0 && origin.y <= mipHeight - size.height, "Vertical extent at mipmap level \(mipmapLevel)", sourceLocation: sourceLocation)
        let bytesPerTexel = try texelByteCount(type, format: pixelFormat, sourceLocation: sourceLocation)
        return (bounds, size.width * bytesPerTexel)
    }
}

extension SIMD4 where Scalar == UInt8 { package func maximumDifference(from other: Self) -> UInt8 { (pointwiseMax(self, other) &- pointwiseMin(self, other)).max() } }

extension Collection where Element == any MTLBinding {
    package func expectBuffer<Layout>(_: Layout.Type, at index: Int, fields: [PartialKeyPath<Layout>] = [], sourceLocation: SourceLocation = #Testing::sourceLocation) throws {
        let slot: Comment = "Metal buffer \(index) for \(Layout.self)"
        let reflected = first { $0.type == .buffer && $0.index == index } as? any MTLBufferBinding
        let buffer = try #require(reflected, slot, sourceLocation: sourceLocation)
        let pointer = buffer.bufferPointerType
        let stride = pointer?.dataSize ?? buffer.bufferDataSize
        #expect(stride == MemoryLayout<Layout>.stride, "Element stride for \(buffer.name) at buffer \(index)", sourceLocation: sourceLocation)
        if let pointer {
            #expect(pointer.alignment == MemoryLayout<Layout>.alignment, "Pointee alignment for \(buffer.name) at buffer \(index)", sourceLocation: sourceLocation)
        }
        if !fields.isEmpty {
            let structure = try #require(buffer.bufferStructType ?? pointer?.elementStructType(), "Missing struct layout for \(buffer.name) at buffer \(index)", sourceLocation: sourceLocation)
            let offsets = try fields.map { try #require(MemoryLayout<Layout>.offset(of: $0), "Missing stored offset for \($0)", sourceLocation: sourceLocation) }
            #expect(structure.members.map(\.offset) == offsets, "Member offsets for \(buffer.name) at buffer \(index)", sourceLocation: sourceLocation)
        }
    }
}

private func texelByteCount<Pixel: BitwiseCopyable>(_: Pixel.Type, format: MTLPixelFormat, sourceLocation: SourceLocation) throws -> Int {
    let block = PixelLayout(format: format, options: []).block
    try #require(block.width == 1 && block.height == 1, "\(format) must have one texel per block", sourceLocation: sourceLocation)
    try #require(block.bytes == MemoryLayout<Pixel>.size && block.bytes == MemoryLayout<Pixel>.stride, "\(Pixel.self) must match the packed size of \(format)", sourceLocation: sourceLocation)
    return block.bytes
}
