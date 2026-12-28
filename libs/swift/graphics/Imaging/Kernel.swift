internal import Foundation
internal import IOSurface
@unsafe @preconcurrency public import Metal
public import Rendering
internal import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

public protocol ImageKernel: ShaderRecord {}

public protocol SingleImageKernel: ImageKernel {}

public struct ImageColorTable: Sendable {
    public let count: Int
    public let texture: any MTLTexture

    public init(_ samples: [SIMD4<Float>], on device: any MTLDevice, rowWidth: Int? = nil) throws(RenderingError) {
        count = samples.count
        texture = try ImageGPU.table(samples, on: device, rowWidth: rowWidth)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ShaderBundle { public static let imaging = Self(.module, digest: shaderInterfaceDigest) }

extension Pass.Library { public static var imaging: Self { .bundle(.imaging) } }

extension ImageKernel { public static var library: Pass.Library { .imaging } }

extension RawRepresentable<UInt32> where Self: Hashable {
    package func numbering<Value>(_ values: [Value], limit: Int = .max) throws(RenderingError) -> [Self: Value] {
        let roles = (rawValue...).prefix(values.count).compactMap { number in Self(rawValue: number) }
        try RenderingError.require(values.count <= limit && roles.count == values.count, .capacity(values.count, limit: min(limit, roles.count)))
        return Dictionary(uniqueKeysWithValues: zip(roles, values))
    }

    package func resources(following pictures: [any MTLTexture], beside own: [Self: (any MTLTexture)?] = [:], limit: Int = .max) throws(RenderingError) -> [Self: Pass.Plan.Resource] {
        try own.compactMapValues(\.self).merging(numbering(pictures, limit: limit)) { own, _ in own }.mapValues { texture in .texture(texture) }
    }
}

extension SingleImageKernel where Self: BitwiseCopyable {
    public func passes(from source: any MTLTexture, into target: any MTLTexture) throws(RenderingError) -> [Pass] { [try ImageGPU.pass(self, into: target, matching: [source])] }
}

package enum ImageGPU {
    // --- [TEXTURES]

    static func surface(_ reference: any MTLTexture, width: Int? = nil, height: Int? = nil, format: MTLPixelFormat = .rgba32Float) throws(RenderingError) -> any MTLTexture {
        try texture(on: reference.device, width: width ?? reference.width, height: height ?? reference.height, format: format, storage: .private, usage: [.shaderRead, .shaderWrite])
    }

    package static func table(_ samples: [SIMD4<Float>], on device: any MTLDevice, rowWidth: Int? = nil) throws(RenderingError) -> any MTLTexture {
        let width = rowWidth ?? min(samples.count, device.maximumTexture2DExtent)
        let height = width > 0 ? 1 + (samples.count - 1) / width : 0
        try RenderingError.require(!samples.isEmpty && width > 0 && width <= samples.count && height <= Int.max / width, .parameters)
        let target = try texture(on: device, width: width, height: height, format: .rgba32Float, storage: .shared, usage: .shaderRead)
        let (rows, remainder) = samples.count.quotientAndRemainder(dividingBy: width)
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
        return target
    }

    static func texels(of picture: any MTLTexture) -> [SIMD4<Float>] {
        let (width, height) = (picture.width, picture.height)
        return unsafe Array(unsafeUninitializedCapacity: width * height) { texels, count in
            unsafe picture.getBytes(texels.baseAddress.unsafelyUnwrapped, bytesPerRow: width * MemoryLayout<SIMD4<Float>>.stride, from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
            count = width * height
        }
    }

    static func texture(
        on device: any MTLDevice, width: Int, height: Int, format: MTLPixelFormat, storage: MTLStorageMode, usage: MTLTextureUsage, over plane: (surface: IOSurfaceRef, index: Int)? = nil
    ) throws(RenderingError) -> any MTLTexture {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: width, height: height, mipmapped: false)
        (descriptor.storageMode, descriptor.usage) = (storage, usage)
        return try device.texture(descriptor, over: plane)
    }

    // --- [VALIDATION]

    static func match(_ inputs: [any MTLTexture], _ target: any MTLTexture, sampling tables: [any MTLTexture] = [], type: MTLTextureType = .type2D) throws(RenderingError) {
        try RenderingError.requireMatchingExtent(inputs, target, sampling: tables, type: type)
        try RenderingError.requireDisjoint(inputs + tables, from: target)
    }

    // --- [KERNELS]

    static func pass<Record: ShaderRecord & BitwiseCopyable>(
        _ record: Record, function: String = Record.function, into target: any MTLTexture, matching inputs: [any MTLTexture] = [], sampling tables: [any MTLTexture] = [],
        attaching handles: [(WritableKeyPath<Record, metal_table_texture>, (any MTLTexture)?)]? = nil, buffers: [Pass.Argument?] = [], grid: Pass.Grid? = nil
    ) throws(RenderingError) -> Pass {
        try match(inputs, target, sampling: tables)
        return try Pass(record, function: function, into: target, reading: inputs + tables, attaching: handles, buffers: buffers, grid: grid)
    }

    static func kernel(
        _ function: String, into target: any MTLTexture, alsoWriting outputs: [any MTLTexture] = [], reading inputs: [(any MTLTexture)?] = [], buffers: [Pass.Argument?] = [], grid: Pass.Grid? = nil,
        indirectReads: [any MTLAllocation]? = nil
    ) -> Pass {
        let accesses = indirectReads.map { $0.map { PassResourceUsage(resource: $0, access: .read(stages: .dispatch)) } }
        let arguments = accesses.map { uses in buffers.prefix(1).map { $0?.declaringAccesses(uses) } + buffers.dropFirst() } ?? buffers
        return Pass(function, bindings: Pass.bindings([target] + outputs + inputs, buffers: arguments), library: .imaging, grid: grid)
    }
}
