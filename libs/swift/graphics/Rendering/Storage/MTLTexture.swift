@unsafe @preconcurrency public import Metal
internal import ShadingLayout

// --- [OPERATIONS] ----------------------------------------------------------------------

extension MTLTexture {
    public var extent: SIMD2<Int> { SIMD2(width, height) }

    public func allows(_ usage: MTLTextureUsage) -> Bool {
        (usage == .renderTarget || !isFramebufferOnly && storageMode != .memoryless) && (self.usage == .unknown || self.usage.isSuperset(of: usage))
            && (!usage.contains(.shaderWrite) || !pixelFormat.layout.requiresTextureBuffer)
    }

    public func rgba32FloatTexels(slice: Int = 0, level: Int = 0) throws(RenderingError) -> [SIMD4<Float>] {
        try RenderingError.require(pixelFormat == .rgba32Float, .pixelFormat(.rgba32Float))
        return try texels(of: SIMD4<Float>.self, slice: slice, level: level)
    }

    public func texels<Sample: ConvertibleFromBytes>(of type: Sample.Type, in region: MTLRegion? = nil, slice: Int = 0, level: Int = 0) throws(RenderingError) -> [Sample] {
        try texels(type, slice: slice, level: level, region: region)
    }

    package func texels<Sample: BitwiseCopyable>(_ type: Sample.Type, slice: Int = 0, level: Int = 0, region: MTLRegion? = nil) throws(RenderingError) -> [Sample] {
        let layout = try texelLayout(of: type, in: region, slice: slice, level: level)
        return unsafe Array(unsafeUninitializedCapacity: layout.count) { texels, count in
            unsafe getBytes(texels.baseAddress.unsafelyUnwrapped, bytesPerRow: layout.row, bytesPerImage: layout.image, from: layout.region, mipmapLevel: level, slice: slice)
            count = texels.count
        }
    }

    public func replace<Sample: BitwiseCopyable>(texels: Span<Sample>, in region: MTLRegion? = nil, slice: Int = 0, level: Int = 0) throws(RenderingError) {
        let layout = try texelLayout(of: Sample.self, in: region, slice: slice, level: level)
        try RenderingError.require(texels.count >= layout.count, .capacity(layout.count, limit: texels.count))
        texels.withUnsafeBytes { bytes in
            unsafe replace(region: layout.region, mipmapLevel: level, slice: slice, withBytes: bytes.baseAddress.unsafelyUnwrapped, bytesPerRow: layout.row, bytesPerImage: layout.image)
        }
    }

    private func texelLayout<Sample: BitwiseCopyable>(
        of type: Sample.Type, in region: MTLRegion?, slice: Int, level: Int
    ) throws(RenderingError) -> (region: MTLRegion, count: Int, row: Int, image: Int) {
        try RenderingError.require(storageMode == .shared, .storageMode(.shared))
        try pixelFormat.requireTexel(type)
        let stride = MemoryLayout<Sample>.stride
        let area = region ?? MTLRegion(origin: MTLOrigin(), size: Transfer.Place(texture: self, level: level).size)
        let (pitch, overflow) = area.size.width.multipliedReportingOverflow(by: stride)
        try RenderingError.require(!overflow, .region)
        let layout = try transfer(into: area, slice: slice, level: level, options: [], bytesPerRow: pitch)
        return (area, layout.required_bytes / stride, layout.row_stride, textureType == .type3D ? layout.image_stride : 0)
    }
}

extension MTLTextureDescriptor {
    public static func plane(_ format: MTLPixelFormat, over size: SIMD2<Int>, usage: MTLTextureUsage = [.shaderRead, .shaderWrite]) -> sending MTLTextureDescriptor {
        let descriptor = MTLTextureDescriptor()
        (descriptor.pixelFormat, descriptor.width, descriptor.height) = (format, size.x, size.y)
        (descriptor.usage, descriptor.storageMode) = (usage, .private)
        return descriptor
    }
}

extension MTLBuffer {
    @unsafe public func initialize<Row: BitwiseCopyable>(as type: Row.Type, _ fill: (inout OutputSpan<Row>) throws(RenderingError) -> Void) throws(RenderingError) {
        defer { extendLifetime(self) }
        try RenderingError.require(storageMode == .shared, .storageMode(.shared))
        let stride = MemoryLayout<Row>.stride
        let start = unsafe contents()
        try RenderingError.require(length.isMultiple(of: stride) && Int(bitPattern: start).isMultiple(of: MemoryLayout<Row>.alignment), .region)
        let count = length / stride
        let memory = unsafe UnsafeMutableBufferPointer(start: start.bindMemory(to: type, capacity: count), count: count)
        var output = unsafe OutputSpan(buffer: memory, initializedCount: 0)
        try fill(&output)
        let written = unsafe output.finalize(for: memory)
        try RenderingError.require(written == count, .region)
    }

    @unsafe public func rows<Row: BitwiseCopyable>(of type: Row.Type, offset: Int = 0, count: Int? = nil) throws(RenderingError) -> [Row] {
        try unsafe withRowBytes(of: type, offset: offset, count: count) { bytes in
            let stride = MemoryLayout<Row>.stride
            return (0..<(bytes.byteCount / stride)).map { index in unsafe bytes.unsafeLoadUnaligned(fromByteOffset: index * stride, as: type) }
        }
    }

    @unsafe public func withRows<Row: BitwiseCopyable, Value: ~Copyable>(
        of type: Row.Type, offset: Int = 0, count: Int? = nil, _ read: (Span<Row>) throws(RenderingError) -> Value
    ) throws(RenderingError) -> Value {
        try unsafe withRowBytes(of: type, offset: offset, count: count) { bytes throws(RenderingError) in
            try bytes.withUnsafeBytes { storage throws(RenderingError) in
                try RenderingError.require(Int(bitPattern: storage.baseAddress).isMultiple(of: MemoryLayout<Row>.alignment), .region)
                return try unsafe read(Span(_unsafeBytes: storage))
            }
        }
    }

    @unsafe public func withBytes<Value: ~Copyable>(offset: Int = 0, length: Int? = nil, _ read: (RawSpan) throws(RenderingError) -> Value) throws(RenderingError) -> Value {
        try unsafe withRowBytes(of: UInt8.self, offset: offset, count: length, read)
    }

    @unsafe public func withMutableBytes<Value: ~Copyable>(offset: Int = 0, length: Int? = nil, _ write: (inout MutableRawSpan) throws(RenderingError) -> Value) throws(RenderingError) -> Value {
        defer { extendLifetime(self) }
        let range = try region(offset: offset, length: length)
        try RenderingError.require(storageMode == .shared, .storageMode(.shared))
        let start = unsafe contents().advanced(by: range.lowerBound)
        var bytes = unsafe MutableRawSpan(_unsafeStart: start, byteCount: range.count)
        return try write(&bytes)
    }

    @unsafe private func withRowBytes<Row: BitwiseCopyable, Value: ~Copyable>(
        of _: Row.Type, offset: Int, count: Int?, _ read: (RawSpan) throws(RenderingError) -> Value
    ) throws(RenderingError) -> Value {
        defer { extendLifetime(self) }
        let bytes = try region(offset: offset)
        let stride = MemoryLayout<Row>.stride
        let total = bytes.count / stride
        let selected = count ?? total
        try RenderingError.require(storageMode == .shared, .storageMode(.shared))
        try RenderingError.require(0...total ~= selected && (count != nil || bytes.count.isMultiple(of: stride)), .region)
        let storage = unsafe UnsafeRawBufferPointer(start: selected == 0 ? nil : contents() + offset, count: selected * stride)
        return try unsafe read(RawSpan(_unsafeBytes: storage))
    }

    public func region(offset: Int, length: Int? = nil) throws(RenderingError) -> Range<Int> {
        try RenderingError.require(0...self.length ~= offset, .region)
        let available = self.length - offset
        let count = length ?? available
        try RenderingError.require(0...available ~= count, .region)
        return offset..<(offset + count)
    }
}
