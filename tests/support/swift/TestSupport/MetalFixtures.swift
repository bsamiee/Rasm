internal import ImagingLayout
package import Metal
package import Testing

package enum TextureFixtureError: Error {
    case extent(width: Int, height: Int, limit: Int)
    case allocation(width: Int, height: Int, format: MTLPixelFormat, usage: MTLTextureUsage, storageMode: MTLStorageMode)
    case readback(storageMode: MTLStorageMode, textureType: MTLTextureType, framebufferOnly: Bool)
    case mipmapLevel(Int, count: Int)
    case region(origin: SIMD3<Int>, size: SIMD3<Int>, mipmapLevel: Int)
    case pixelType(format: MTLPixelFormat, requested: Any.Type)
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension MTLDevice {
    package func makeTexture(
        width: Int, height: Int, pixelFormat: MTLPixelFormat = .rgba8Unorm, usage: MTLTextureUsage = [.shaderRead, .shaderWrite, .renderTarget], storageMode: MTLStorageMode = .shared
    ) throws(TextureFixtureError) -> any MTLTexture {
        let limit = pixelTransferMaximumRowBlocks(self, type: .type2D, block: PixelBlock(bytes: 1, width: 1, height: 1))
        guard width > 0, width <= limit, height > 0, height <= limit else { throw .extent(width: width, height: height, limit: limit) }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: pixelFormat, width: width, height: height, mipmapped: false)
        descriptor.storageMode = storageMode
        descriptor.usage = usage
        guard pixelFormat != .invalid, let texture = makeTexture(descriptor: descriptor) else {
            throw .allocation(width: width, height: height, format: pixelFormat, usage: usage, storageMode: storageMode)
        }
        return texture
    }

    package func makeTexture<Pixel: FullyInhabited>(
        width: Int, height: Int, pixelFormat: MTLPixelFormat = .rgba8Unorm, usage: MTLTextureUsage = .shaderRead, texel: (_ x: Int, _ y: Int) -> Pixel
    ) throws(TextureFixtureError) -> any MTLTexture {
        let bytesPerTexel = try texelByteCount(Pixel.self, format: pixelFormat)
        let texture = try makeTexture(width: width, height: height, pixelFormat: pixelFormat, usage: usage)
        let region = MTLRegionMake2D(0, 0, width, height)
        (0..<(width * height)).map { index in
            let (y, x) = index.quotientAndRemainder(dividingBy: width)
            return texel(x, y)
        }.withUnsafeBytes { data in
            unsafe texture.replace(region: region, mipmapLevel: 0, withBytes: data.baseAddress.unsafelyUnwrapped, bytesPerRow: width * bytesPerTexel)
        }
        return texture
    }
}

extension MTLTexture {
    package func texel<Pixel: ConvertibleFromBytes>(_ x: Int, _ y: Int, mipmapLevel: Int = 0, as type: Pixel.Type = SIMD4<UInt8>.self) throws(TextureFixtureError) -> Pixel {
        let (region, rowBytes) = try readback(in: MTLRegionMake2D(x, y, 1, 1), mipmapLevel: mipmapLevel, as: type)
        return withUnsafeTemporaryAllocation(of: type, capacity: 1) { pixel in
            unsafe getBytes(pixel.baseAddress.unsafelyUnwrapped, bytesPerRow: rowBytes, from: region, mipmapLevel: mipmapLevel)
            return unsafe pixel[0]
        }
    }

    package func texels<Pixel: ConvertibleFromBytes>(in region: MTLRegion? = nil, mipmapLevel: Int = 0, as type: Pixel.Type = SIMD4<UInt8>.self) throws(TextureFixtureError) -> [Pixel] {
        let (bounds, rowBytes) = try readback(in: region, mipmapLevel: mipmapLevel, as: type)
        return unsafe Array(unsafeUninitializedCapacity: bounds.size.width * bounds.size.height) { pixels, initialized in
            unsafe getBytes(pixels.baseAddress.unsafelyUnwrapped, bytesPerRow: rowBytes, from: bounds, mipmapLevel: mipmapLevel)
            initialized = pixels.count
        }
    }

    private func readback<Pixel: ConvertibleFromBytes>(in region: MTLRegion?, mipmapLevel: Int, as type: Pixel.Type) throws(TextureFixtureError) -> (MTLRegion, Int) {
        guard storageMode == .shared, textureType == .type2D, !isFramebufferOnly else {
            throw .readback(storageMode: storageMode, textureType: textureType, framebufferOnly: isFramebufferOnly)
        }
        let levels = mipmapLevelCount
        guard (0..<levels).contains(mipmapLevel) else { throw .mipmapLevel(mipmapLevel, count: levels) }
        let mipWidth = max(1, width >> mipmapLevel)
        let mipHeight = max(1, height >> mipmapLevel)
        let bounds = region ?? MTLRegionMake2D(0, 0, mipWidth, mipHeight)
        let origin = bounds.origin
        let size = bounds.size
        guard origin.z == 0, size.depth == 1, origin.x >= 0, origin.y >= 0, size.width > 0, size.height > 0,
            origin.x <= mipWidth - size.width, origin.y <= mipHeight - size.height
        else {
            throw .region(origin: SIMD3(origin.x, origin.y, origin.z), size: SIMD3(size.width, size.height, size.depth), mipmapLevel: mipmapLevel)
        }
        let bytesPerTexel = try texelByteCount(type, format: pixelFormat)
        return (bounds, size.width * bytesPerTexel)
    }
}

extension SIMD4 where Scalar == UInt8 { package func maximumDifference(from other: Self) -> UInt8 { (pointwiseMax(self, other) &- pointwiseMin(self, other)).max() } }

extension Collection where Element == any MTLBinding {
    package func expectBuffer<Layout>(_: Layout.Type, at index: Int, fields: [PartialKeyPath<Layout>] = [], sourceLocation: SourceLocation = #Testing::sourceLocation) throws {
        let slot: Comment = "Metal buffer \(index) for \(Layout.self)"
        let reflected = first { $0.type == .buffer && $0.index == index } as? any MTLBufferBinding
        let buffer = try #require(reflected, slot, sourceLocation: sourceLocation)
        #expect(buffer.isUsed, "Binding \(buffer.name) at buffer \(index) is used by the shader", sourceLocation: sourceLocation)
        let pointer = buffer.bufferPointerType
        let stride = pointer?.dataSize ?? buffer.bufferDataSize
        let alignment = pointer?.alignment ?? buffer.bufferAlignment
        #expect(stride == MemoryLayout<Layout>.stride, "Element stride for \(buffer.name) at buffer \(index)", sourceLocation: sourceLocation)
        #expect(alignment == MemoryLayout<Layout>.alignment, "Element alignment for \(buffer.name) at buffer \(index)", sourceLocation: sourceLocation)
        if !fields.isEmpty {
            let structure = try #require(buffer.bufferStructType ?? pointer?.elementStructType(), "Missing struct layout for \(buffer.name) at buffer \(index)", sourceLocation: sourceLocation)
            let members = structure.members
            #expect(members.count == fields.count, "Member count for \(buffer.name) at buffer \(index)", sourceLocation: sourceLocation)
            try zip(members, fields).forEach { member, field in
                let offset = try #require(MemoryLayout<Layout>.offset(of: field), "Missing stored offset for \(field)", sourceLocation: sourceLocation)
                #expect(member.offset == offset, "Offset of \(member.name) against \(field) for \(buffer.name) at buffer \(index)", sourceLocation: sourceLocation)
            }
        }
    }
}

private func texelByteCount<Pixel: ConvertibleFromBytes>(_ type: Pixel.Type, format: MTLPixelFormat) throws(TextureFixtureError) -> Int {
    let layout = PixelLayout(format: format, options: [])
    let block = layout.block
    guard block.width == 1, block.height == 1, block.bytes == MemoryLayout<Pixel>.size, block.bytes == MemoryLayout<Pixel>.stride else {
        throw .pixelType(format: format, requested: type)
    }

    func matches<Scalar: SIMDScalar>(_ scalar: Scalar.Type) -> Bool {
        switch layout.channels {
        case 1: type == scalar
        case 2: type == SIMD2<Scalar>.self
        case 3: type == InlineArray<3, Scalar>.self
        case 4: type == SIMD4<Scalar>.self
        default: false
        }
    }

    let matchesLayout =
        switch layout.component {
        case .uchar: matches(UInt8.self)
        case .char: matches(Int8.self)
        case .ushort: matches(UInt16.self)
        case .short: matches(Int16.self)
        case .uint: matches(UInt32.self)
        case .int: matches(Int32.self)
        case .half: matches(Float16.self)
        case .float: matches(Float.self)
        case .none: type == UInt16.self || type == UInt32.self || type == UInt64.self
        default: false
        }
    guard matchesLayout else { throw .pixelType(format: format, requested: type) }
    return block.bytes
}
