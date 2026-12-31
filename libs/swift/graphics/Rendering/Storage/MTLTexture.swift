@unsafe @preconcurrency package import Metal
internal import ShadingLayout

// --- [OPERATIONS] ----------------------------------------------------------------------

extension MTLTexture {
    package var extent: SIMD2<Int> { SIMD2(width, height) }

    package func allows(_ usage: MTLTextureUsage) -> Bool {
        (usage == .renderTarget || !isFramebufferOnly && storageMode != .memoryless) && (self.usage == .unknown || self.usage.isSuperset(of: usage))
    }

    package func rgba32FloatTexels(slice: Int = 0, level: Int = 0) throws(RenderingError) -> [SIMD4<Float>] {
        try RenderingError.require(pixelFormat == .rgba32Float, .pixelFormat(.rgba32Float))
        return try texels(SIMD4<Float>.self, slice: slice, level: level)
    }

    package func texels<Sample: BitwiseCopyable>(_: Sample.Type, slice: Int = 0, level: Int = 0) throws(RenderingError) -> [Sample] {
        let block = pixelFormat.layout.block
        try RenderingError.require(storageMode == .shared, .storageMode(.shared))
        try RenderingError.require(allows([]) && sampleCount == 1, .parameters)
        try RenderingError.require(block.width == 1 && block.height == 1 && block.bytes == MemoryLayout<Sample>.stride, .pixelFormat(pixelFormat))
        try RenderingError.require(0..<mipmapLevelCount ~= level && 0..<sliceCount ~= slice, .region)
        let (width, height, depth) = (max(1, self.width >> level), max(1, self.height >> level), max(1, self.depth >> level))
        let region = MTLRegionMake3D(0, 0, 0, width, height, depth)
        let transfer = imaging_pixel_transfer(block: block, extent: region.size, rowStride: 0, imageStride: imaging_pixel_image_stride(packing: .tight, bytes: 0))
        try RenderingError.require(transfer.required_bytes > 0, .region)
        let bytesPerImage = textureType == .type3D ? transfer.image_stride : 0
        return unsafe Array(unsafeUninitializedCapacity: transfer.required_bytes / block.bytes) { texels, count in
            unsafe getBytes(texels.baseAddress.unsafelyUnwrapped, bytesPerRow: transfer.row_stride, bytesPerImage: bytesPerImage, from: region, mipmapLevel: level, slice: slice)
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
    @unsafe package func initialize<Row: BitwiseCopyable>(as type: Row.Type, _ fill: (inout OutputSpan<Row>) throws(RenderingError) -> Void) throws(RenderingError) {
        defer { extendLifetime(self) }
        try RenderingError.require(storageMode == .shared, .storageMode(.shared))
        let stride = MemoryLayout<Row>.stride
        try RenderingError.require(length.isMultiple(of: stride), .region)
        let count = length / stride
        let memory = unsafe UnsafeMutableBufferPointer(start: contents().bindMemory(to: type, capacity: count), count: count)
        var output = unsafe OutputSpan(buffer: memory, initializedCount: 0)
        try fill(&output)
        let written = unsafe output.finalize(for: memory)
        try RenderingError.require(written == count, .region)
    }

    @unsafe package func rows<Row: BitwiseCopyable>(of type: Row.Type, offset: Int = 0, count: Int? = nil) throws(RenderingError) -> [Row] {
        try unsafe withRowBytes(of: type, offset: offset, count: count) { bytes in
            let stride = MemoryLayout<Row>.stride
            return (0..<(bytes.count / stride)).map { index in unsafe bytes.loadUnaligned(fromByteOffset: index * stride, as: type) }
        }
    }

    @unsafe package func withRows<Row: BitwiseCopyable, Value: ~Copyable>(
        of type: Row.Type, offset: Int = 0, count: Int? = nil, _ read: (Span<Row>) throws(RenderingError) -> Value
    ) throws(RenderingError) -> Value {
        try unsafe withRowBytes(of: type, offset: offset, count: count) { bytes throws(RenderingError) in
            try RenderingError.require(Int(bitPattern: bytes.baseAddress).isMultiple(of: MemoryLayout<Row>.alignment), .region)
            return try unsafe read(Span(_unsafeBytes: bytes))
        }
    }

    @unsafe private func withRowBytes<Row: BitwiseCopyable, Value: ~Copyable>(
        of _: Row.Type, offset: Int, count: Int?, _ read: (UnsafeRawBufferPointer) throws(RenderingError) -> Value
    ) throws(RenderingError) -> Value {
        let bytes = try region(offset: offset)
        let stride = MemoryLayout<Row>.stride
        let total = bytes.count / stride
        let selected = count ?? total
        try RenderingError.require(storageMode == .shared, .storageMode(.shared))
        try RenderingError.require(0...total ~= selected && (count != nil || bytes.count.isMultiple(of: stride)), .region)
        return try withExtendedLifetime(self) { () throws(RenderingError) in try unsafe read(UnsafeRawBufferPointer(start: selected == 0 ? nil : contents() + offset, count: selected * stride)) }
    }

    package func region(offset: Int, length: Int? = nil) throws(RenderingError) -> Range<Int> {
        try RenderingError.require(0...self.length ~= offset && 0...(self.length - offset) ~= length ?? 0, .region)
        return offset..<(length.map { length in offset + length } ?? self.length)
    }
}
