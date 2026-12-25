public import Metal

// --- [TYPES] ---------------------------------------------------------------------------

public struct Texels<Value: BitwiseCopyable & Sendable>: Sendable {
    public let format: MTLPixelFormat

    public init(_ format: MTLPixelFormat, of _: Value.Type = Value.self) { self.format = format }
}

public enum AllocationError: Error, Equatable {
    case buffer(bytes: Int)
    case image(width: Int, height: Int)
    case texture(MTLPixelFormat, width: Int, height: Int)
    case unreadable(MTLPixelFormat, as: MTLPixelFormat, storage: MTLStorageMode)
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
extension Texels<UInt32> { public static var r32UInt: Self { Self(.r32Uint) } }

// --- [TEXTURES] ------------------------------------------------------------------------

extension MTLDevice {
    public func texture<Value>(
        _ texels: Texels<Value>, _ width: Int, _ height: Int, usage: MTLTextureUsage = [.shaderRead, .shaderWrite, .renderTarget], _ value: (_ x: Int, _ y: Int) -> Value
    ) throws(AllocationError) -> any MTLTexture {
        let texture = try shared(texels.format, width, height, usage)
        Raster(width: width, height: height, value).values.withUnsafeBytes { bytes in unsafe texture.fill(bytes) }
        return texture
    }

    public func output<Value>(_ texels: Texels<Value>, _ width: Int, _ height: Int, usage: MTLTextureUsage = [.shaderRead, .shaderWrite, .renderTarget]) throws(AllocationError) -> any MTLTexture {
        let texture = try shared(texels.format, width, height, usage)
        [UInt8](repeating: .max, count: width * height * MemoryLayout<Value>.stride).withUnsafeBytes { bytes in unsafe texture.fill(bytes) }
        return texture
    }

    private func shared(_ format: MTLPixelFormat, _ width: Int, _ height: Int, _ usage: MTLTextureUsage) throws(AllocationError) -> any MTLTexture {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: width, height: height, mipmapped: false)
        (descriptor.storageMode, descriptor.usage) = (.shared, usage)
        return switch makeTexture(descriptor: descriptor) {
        case let texture?: texture
        case nil: throw .texture(format, width: width, height: height)
        }
    }
}

extension MTLTexture {
    public func values<Value>(_ texels: Texels<Value>, level: Int = 0) throws(AllocationError) -> Raster<Value> {
        let (width, height) = (max(1, width >> level), max(1, height >> level))
        return switch (pixelFormat, storageMode) {
        case (texels.format, .shared), (texels.format, .managed):
            Raster(
                width: width, height: height,
                values: unsafe Array(unsafeUninitializedCapacity: width * height) { values, count in
                    unsafe values.baseAddress.map { start in unsafe getBytes(start, bytesPerRow: width * MemoryLayout<Value>.stride, from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: level) }
                    count = width * height
                })
        default: throw .unreadable(pixelFormat, as: texels.format, storage: storageMode)
        }
    }

    fileprivate func fill(_ bytes: UnsafeRawBufferPointer) {
        unsafe bytes.baseAddress.map { start in unsafe replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0, withBytes: start, bytesPerRow: bytes.count / height) }
    }
}

// --- [BUFFERS] -------------------------------------------------------------------------

extension MTLDevice {
    public func buffer<Value: BitwiseCopyable>(_ values: [Value]) throws(AllocationError) -> any MTLBuffer {
        let buffer = values.withUnsafeBytes { bytes in unsafe bytes.baseAddress.flatMap { start in unsafe makeBuffer(bytes: start, length: bytes.count, options: .storageModeShared) } }
        return switch buffer {
        case let buffer?: buffer
        case nil: throw .buffer(bytes: values.count * MemoryLayout<Value>.stride)
        }
    }

    public func output<Value: BitwiseCopyable>(of _: Value.Type, count: Int) throws(AllocationError) -> any MTLBuffer {
        try buffer([UInt8](repeating: .max, count: count * MemoryLayout<Value>.stride))
    }
}

extension MTLBuffer { public func values<Value: BitwiseCopyable>(_: Value.Type) -> [Value] { unsafe Array(UnsafeRawBufferPointer(start: contents(), count: length).bindMemory(to: Value.self)) } }
