internal import Foundation
internal import IOSurface
@unsafe @preconcurrency public import Metal
public import Rendering
internal import SchedulingLayout

// --- [TYPES] ---------------------------------------------------------------------------

public protocol ImageKernel: ShaderRecord {}

extension ImageKernel { public static var library: Pass.Library { .imaging } }

public struct ImageColorTable: Sendable {
    public let count: Int
    public let texture: any MTLTexture

    public init(_ samples: [SIMD4<Float>], on device: any MTLDevice, rowWidth: Int? = nil) throws(RenderingError) {
        let width = rowWidth ?? min(samples.count, device.maximumTexture2DExtent)
        try RenderingError.require(width > 0 && width <= samples.count, .parameters)
        let (rows, remainder) = samples.count.quotientAndRemainder(dividingBy: width)
        let target = try device.texture(width: width, height: rows + (remainder == 0 ? 0 : 1), storage: .shared, usage: .shaderRead)
        let bytesPerRow = width * MemoryLayout<SIMD4<Float>>.stride
        func write(_ pixels: Span<SIMD4<Float>>, at row: Int) {
            let region = MTLRegionMake2D(0, row, width, pixels.count / width)
            pixels.withUnsafeBytes { bytes in unsafe target.replace(region: region, mipmapLevel: 0, withBytes: bytes.baseAddress.unsafelyUnwrapped, bytesPerRow: bytesPerRow) }
        }
        write(samples.span.extracting(first: rows * width), at: 0)
        switch remainder {
        case 0: ()
        default:
            let tail = samples.suffix(remainder) + repeatElement(SIMD4<Float>.zero, count: width - remainder)
            write(tail.span, at: rows)
        }
        (count, texture) = (samples.count, target)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ShaderBundle { public static let imaging = Self(.module, digest: shaderInterfaceDigest) }

extension Pass.Library { public static var imaging: Self { .bundle(.imaging) } }

extension Pass.Plan {
    @safe init<Record: BitwiseCopyable & Sendable, Role: RawRepresentable<UInt32> & Hashable>(
        _ planner: @escaping @Sendable (UnsafePointer<Record>, UnsafePointer<scheduling_request>, UnsafeMutableRawPointer?, Int, UnsafeMutablePointer<scheduling_refusal>?) -> Int, _ record: Record,
        size: SIMD2<Int>? = nil, sampling: [Role: (any MTLTexture)?], writing: [Role: (any MTLTexture)?], making: Set<Role> = [], stream: Stream? = nil, step: Int? = nil
    ) { self.init(planner, record, size: size, reading: sampling.resources, writing: writing.resources, making: making, stream: stream, step: step, library: .imaging) }
}

extension Dictionary where Value == (any MTLTexture)? { var resources: [Key: Pass.Plan.Resource] { compactMapValues { texture in texture.map { .texture($0) } } } }

extension RawRepresentable<UInt32> where Self: Hashable {
    func binding<Value>(_ values: some Sequence<Value>) -> [Self: Value] {
        Dictionary(uniqueKeysWithValues: zip(rawValue...UInt32.max, values).compactMap { number, value in Self(rawValue: number).map { role in (role, value) } })
    }

    func numbering<Value>(_ values: [Value], limit: Int = .max) throws(RenderingError) -> [Self: Value] {
        let bound = binding(values)
        try RenderingError.require(values.count <= limit && bound.count == values.count, .capacity(values.count, limit: min(limit, bound.count)))
        return bound
    }

    package func resources(following pictures: [any MTLTexture], beside own: [Self: (any MTLTexture)?] = [:], limit: Int = .max) throws(RenderingError) -> [Self: Pass.Plan.Resource] {
        try own.compactMapValues(\.self).merging(numbering(pictures, limit: limit)) { own, _ in own }.mapValues { texture in .texture(texture) }
    }
}

extension MTLTexture {
    var rgba32FloatTexels: [SIMD4<Float>] {
        unsafe Array(unsafeUninitializedCapacity: width * height) { texels, count in
            unsafe getBytes(texels.baseAddress.unsafelyUnwrapped, bytesPerRow: width * MemoryLayout<SIMD4<Float>>.stride, from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
            count = width * height
        }
    }
}

extension MTLDevice {
    func texture(
        width: Int, height: Int, format: MTLPixelFormat = .rgba32Float, storage: MTLStorageMode = .private, usage: MTLTextureUsage = [.shaderRead, .shaderWrite],
        over plane: (surface: IOSurfaceRef, index: Int)? = nil
    ) throws(RenderingError) -> any MTLTexture {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: width, height: height, mipmapped: false)
        (descriptor.storageMode, descriptor.usage) = (storage, usage)
        return try texture(descriptor, over: plane)
    }
}
