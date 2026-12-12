internal import Algorithms
internal import Encoding
internal import ImagingLayout
internal import ShadingLayout
@unsafe @preconcurrency internal import Metal

// --- [OPERATIONS] ----------------------------------------------------------------------

enum ImageGPU {
    static let origin = Pass.Argument.value(GridOrigin())

    static func surface(_ reference: any MTLTexture, width: Int? = nil, height: Int? = nil, format: MTLPixelFormat = .rgba32Float) throws(DomainError<MetalPipelineReason>) -> any MTLTexture {
        try texture(on: reference.device, width: width ?? reference.width, height: height ?? reference.height, format: format, storage: .private, usage: [.shaderRead, .shaderWrite])
    }

    static func table(_ samples: [SIMD4<Float>], on device: any MTLDevice, rowWidth: Int? = nil) throws(DomainError<MetalPipelineReason>) -> any MTLTexture {
        let width = rowWidth ?? min(samples.count, 4_096)
        let height = width > 0 ? 1 + (samples.count - 1) / width : 0
        let _: Void =
            switch !samples.isEmpty && width > 0 && width <= samples.count && height <= Int.max / width {
            case true: ()
            case false: throw .init(subject: "Image table", reason: .invalidPassUsage("A texture table requires at least one sample and a valid row width"))
            }
        let target = try texture(on: device, width: width, height: height, format: .rgba32Float, storage: .shared, usage: .shaderRead)
        let (rows, remainder) = samples.count.quotientAndRemainder(dividingBy: width)
        let stride = MemoryLayout<SIMD4<Float>>.stride
        samples.withUnsafeBufferPointer { values in
            switch values.baseAddress {
            case let address?:
                unsafe target.replace(region: MTLRegionMake2D(0, 0, width, rows), mipmapLevel: 0, withBytes: address, bytesPerRow: width * stride)
                switch remainder {
                case 0: ()
                default:
                    let first = rows * width
                    let tail = samples[first...] + repeatElement(SIMD4<Float>.zero, count: width - remainder)
                    tail.withUnsafeBufferPointer { row in
                        switch row.baseAddress {
                        case let address?: unsafe target.replace(region: MTLRegionMake2D(0, rows, width, 1), mipmapLevel: 0, withBytes: address, bytesPerRow: width * stride)
                        case nil: ()
                        }
                    }
                }
            case nil: ()
            }
        }
        return target
    }

    static func buffer<T: BitwiseCopyable>(_ values: [T], on device: any MTLDevice) throws(DomainError<MetalPipelineReason>) -> any MTLBuffer {
        let buffer: (any MTLBuffer)? = values.withUnsafeBytes { bytes in
            switch bytes.baseAddress {
            case let address?: unsafe device.makeBuffer(bytes: address, length: bytes.count, options: .storageModeShared)
            case nil: nil
            }
        }
        return switch buffer {
        case let buffer?: buffer
        case nil: throw .init(subject: "Image data", reason: .resourceCreationFailed("MTLBuffer"))
        }
    }

    static func texture(
        on device: any MTLDevice, width: Int, height: Int, format: MTLPixelFormat, storage: MTLStorageMode, usage: MTLTextureUsage
    ) throws(DomainError<MetalPipelineReason>) -> any MTLTexture {
        try require(width > 0 && height > 0 && width <= 16_384 && height <= 16_384, "Image", "Invalid 2D texture extent \(width) × \(height)")
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: width, height: height, mipmapped: false)
        descriptor.storageMode = storage
        descriptor.usage = usage
        return switch device.makeTexture(descriptor: descriptor) {
        case let texture?: texture
        case nil: throw .init(subject: "Image", reason: .resourceCreationFailed("MTLTexture \(width) × \(height)"))
        }
    }

    static func require(_ valid: Bool, _ subject: String, _ reason: @autoclosure () -> String) throws(DomainError<MetalPipelineReason>) {
        switch valid {
        case true: ()
        case false: throw .init(subject: subject, reason: .invalidPassUsage(reason()))
        }
    }

    static func match(_ inputs: [any MTLTexture], _ target: any MTLTexture, _ subject: String) throws(DomainError<MetalPipelineReason>) {
        try require(
            target.textureType == .type2D
                && inputs.allSatisfy { input in input.textureType == .type2D && input.device === target.device && input.width == target.width && input.height == target.height && input !== target },
            subject, "Read textures must be distinct 2D textures with the destination's device and pixel extent")
    }

    static func bindings(_ textures: [any MTLTexture], buffers: [Pass.Argument] = []) -> [Pass.Binding: Pass.Argument] {
        let textures = textures.enumerated().lazy.map { index, texture in (Pass.Binding.texture(index), Pass.Argument.texture(texture)) }
        let buffers = buffers.enumerated().lazy.map { index, buffer in (Pass.Binding.buffer(index), buffer) }
        return Dictionary(uniqueKeysWithValues: chain(textures, buffers))
    }

    static func attach<T>(_ parameters: T, _ resources: [(WritableKeyPath<T, TextureTableHandle>, (any MTLTexture)?)]) -> T {
        var record = parameters
        resources.forEach { field, texture in record[keyPath: field] = .init(handle: texture?.gpuResourceID._impl ?? 0) }
        return record
    }

    static func kernel(
        _ function: String, into target: any MTLTexture, reading inputs: [any MTLTexture] = [], buffers: [Pass.Argument] = [], grid: Pass.Grid? = nil, indirectReads: [any MTLAllocation]? = nil
    ) -> Pass {
        let buffers =
            indirectReads.map { reads in
                let uses = reads.map { PassResourceUsage(resource: $0, access: .read(stages: .dispatch)) }
                return buffers.prefix(1).map { $0.declaringAccesses(uses) } + buffers.dropFirst()
            } ?? buffers
        return Pass(function, bindings: bindings([target] + inputs, buffers: buffers), library: .rendering, grid: grid)
    }
}
