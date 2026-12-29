public import Metal

// --- [TYPES] ---------------------------------------------------------------------------

public struct Texels<Value: FullyInhabited & Sendable>: Sendable {
    public let format: MTLPixelFormat

    private init(_ format: MTLPixelFormat) { self.format = format }
}

public enum AllocationError: Error, Equatable {
    case buffer(bytes: Int)
    case bufferSize(count: Int, stride: Int, available: Int)
    case image(width: Int, height: Int)
    case mipLevel(Int, count: Int)
    case overrun(bytesPastEnd: Int)
    case texture(MTLPixelFormat, width: Int, height: Int)
    case unreadable(MTLPixelFormat, as: MTLPixelFormat, storage: MTLStorageMode)
    case unreadableBuffer(MTLStorageMode)
}

// --- [FORMATS] -------------------------------------------------------------------------

extension Texels<UInt8> { public static var r8: Self { Self(.r8Unorm) } }

extension Texels<SIMD4<UInt8>> {
    public static var bgra8: Self { Self(.bgra8Unorm) }
    public static var rgba8: Self { Self(.rgba8Unorm) }
    public static var rgba8sRGB: Self { Self(.rgba8Unorm_srgb) }
}

extension Texels<Float16> { public static var r16: Self { Self(.r16Float) } }
extension Texels<SIMD2<Float16>> { public static var rg16: Self { Self(.rg16Float) } }
extension Texels<SIMD4<Float16>> { public static var rgba16: Self { Self(.rgba16Float) } }
extension Texels<Float> { public static var r32: Self { Self(.r32Float) } }
extension Texels<SIMD4<Float>> { public static var rgba32: Self { Self(.rgba32Float) } }
extension Texels<SIMD4<UInt32>> { public static var rgba32UInt: Self { Self(.rgba32Uint) } }
extension Texels<UInt32> { public static var r32UInt: Self { Self(.r32Uint) } }

// --- [TEXTURES] ------------------------------------------------------------------------

extension MTLDevice {
    public func texture<Value>(
        _ texels: Texels<Value>, _ width: Int, _ height: Int, usage: MTLTextureUsage = [.shaderRead, .shaderWrite, .renderTarget], _ value: (_ x: Int, _ y: Int) -> Value
    ) throws(AllocationError) -> any MTLTexture {
        let texture = try self.texture(texels.format, width, height, usage: usage)
        return texture.filled(with: Raster(width: width, height: height, value).values)
    }

    public func texture<Value>(_ texels: Texels<Value>, _ picture: Raster<Value>, usage: MTLTextureUsage = [.shaderRead, .shaderWrite, .renderTarget]) throws(AllocationError) -> any MTLTexture {
        try texture(texels.format, picture.width, picture.height, usage: usage).filled(with: picture.values)
    }

    public func output<Value>(
        _ texels: Texels<Value>, _ width: Int, _ height: Int, usage: MTLTextureUsage = [.shaderRead, .shaderWrite, .renderTarget], storage: MTLStorageMode = .shared
    ) throws(AllocationError) -> any MTLTexture {
        let texture = try self.texture(texels.format, width, height, usage: usage, storage: storage)
        return switch texture.storageMode {
        case .shared: texture.filled(with: [UInt8](repeating: .max, count: width * height * MemoryLayout<Value>.stride))
        default: texture
        }
    }

    public func texture(
        _ format: MTLPixelFormat, _ width: Int, _ height: Int, usage: MTLTextureUsage = [.shaderRead, .shaderWrite, .renderTarget], storage: MTLStorageMode = .shared
    ) throws(AllocationError) -> any MTLTexture {
        let descriptor =
            switch (width, height) {
            case (1..., 1...): MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: width, height: height, mipmapped: false)
            default: throw AllocationError.texture(format, width: width, height: height)
            }
        (descriptor.storageMode, descriptor.usage) = (storage, usage)
        return switch makeTexture(descriptor: descriptor) {
        case let texture?: texture
        case nil: throw .texture(format, width: width, height: height)
        }
    }
}

extension MTLTexture {
    public func raster<Value>(_ texels: Texels<Value>, level: Int = 0) throws(AllocationError) -> Raster<Value> {
        let (width, height) =
            switch level {
            case 0..<mipmapLevelCount where pixelFormat == texels.format && storageMode == .shared && textureType == .type2D && !isFramebufferOnly:
                (max(1, self.width >> level), max(1, self.height >> level))
            case 0..<mipmapLevelCount: throw AllocationError.unreadable(pixelFormat, as: texels.format, storage: storageMode)
            default: throw AllocationError.mipLevel(level, count: mipmapLevelCount)
            }
        let values = unsafe [Value](unsafeUninitializedCapacity: width * height) { values, count in
            unsafe getBytes(values.baseAddress.unsafelyUnwrapped, bytesPerRow: width * MemoryLayout<Value>.stride, from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: level)
            count = width * height
        }
        return Raster(width: width, height: height, values: values)
    }

    fileprivate func filled<Value: BitwiseCopyable>(with values: [Value]) -> any MTLTexture {
        values.withUnsafeBytes { bytes in
            unsafe replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0, withBytes: bytes.baseAddress.unsafelyUnwrapped, bytesPerRow: height == 1 ? 0 : bytes.count / height)
        }
        return self
    }
}

// --- [BUFFERS] -------------------------------------------------------------------------

extension MemoryLayout {
    fileprivate static func byteCount(_ count: Int, margin: Int = 0, within limit: Int) throws(AllocationError) -> Int {
        switch margin {
        case 0...limit where 0...((limit - margin) / stride) ~= count: count * stride + margin
        default: throw .bufferSize(count: count, stride: stride, available: limit)
        }
    }
}

extension MTLDevice {
    public func triangles(_ vertices: [SIMD3<Float>]) throws(AllocationError) -> (points: any MTLBuffer, descriptor: MTL4PrimitiveAccelerationStructureDescriptor) {
        let points = try buffer(vertices)
        let triangles = MTL4AccelerationStructureTriangleGeometryDescriptor()
        triangles.vertexBuffer = MTL4BufferRange(bufferAddress: points.gpuAddress, length: UInt64(points.length))
        (triangles.vertexFormat, triangles.vertexStride, triangles.triangleCount) = (.float3, MemoryLayout<SIMD3<Float>>.stride, vertices.count / 3)
        let descriptor = MTL4PrimitiveAccelerationStructureDescriptor()
        descriptor.geometryDescriptors = [triangles]
        return (points, descriptor)
    }

    public func buffer<Value: BitwiseCopyable>(_ values: [Value]) throws(AllocationError) -> any MTLBuffer {
        let length = try MemoryLayout<Value>.byteCount(values.count, within: maxBufferLength)
        let buffer = values.withUnsafeBytes { bytes in length > 0 ? unsafe makeBuffer(bytes: bytes.baseAddress.unsafelyUnwrapped, length: length, options: .storageModeShared) : nil }
        return switch buffer {
        case let buffer?: buffer
        case nil: throw .buffer(bytes: length)
        }
    }

    public func output<Value: ConvertibleFromBytes>(of _: Value.Type, count: Int, margin: Int = 4_096) throws(AllocationError) -> any MTLBuffer {
        let length = try MemoryLayout<Value>.byteCount(count, margin: margin, within: maxBufferLength)
        let buffer = length > 0 ? makeBuffer(length: length, options: .storageModeShared) : nil
        switch buffer {
        case let buffer?:
            _ = unsafe buffer.contents().initializeMemory(as: UInt8.self, repeating: .max, count: length)
            return buffer
        case nil: throw .buffer(bytes: length)
        }
    }
}

extension MTLBuffer {
    public func values<Value: ConvertibleFromBytes>(_: Value.Type, count: Int) throws(AllocationError) -> [Value] {
        let end = try MemoryLayout<Value>.byteCount(count, within: length)
        defer { withExtendedLifetime(self) {} }
        let bytes =
            switch storageMode {
            case .shared: unsafe UnsafeRawBufferPointer(start: contents(), count: length)
            default: throw AllocationError.unreadableBuffer(storageMode)
            }
        return switch unsafe bytes.dropFirst(end).firstIndex(where: { byte in byte != .max }) {
        case let index?: throw .overrun(bytesPastEnd: index - end)
        case nil:
            unsafe Array(unsafeUninitializedCapacity: count) { values, initialized in
                unsafe UnsafeMutableRawBufferPointer(values).copyMemory(from: bytes.extracting(first: end))
                initialized = count
            }
        }
    }
}
