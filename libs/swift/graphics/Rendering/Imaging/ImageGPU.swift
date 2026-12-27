@unsafe @preconcurrency public import Metal
internal import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

public protocol ImageKernel: ShaderRecord {}

public protocol SingleImageKernel: ImageKernel {}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ImageKernel { public static var library: Pass.Library { .rendering } }

extension SingleImageKernel where Self: BitwiseCopyable {
    public func passes(from source: any MTLTexture, into target: any MTLTexture) throws(RenderingError) -> [Pass] { [try ImageGPU.pass(self, into: target, matching: [source])] }
}

enum ImageGPU {
    static let dispatchWorkLimit = 1 << 33

    // --- [TEXTURES]

    static func surface(_ reference: any MTLTexture, width: Int? = nil, height: Int? = nil, format: MTLPixelFormat = .rgba32Float) throws(RenderingError) -> any MTLTexture {
        try texture(on: reference.device, width: width ?? reference.width, height: height ?? reference.height, format: format, storage: .private, usage: [.shaderRead, .shaderWrite])
    }

    static func table(_ samples: [SIMD4<Float>], on device: any MTLDevice, rowWidth: Int? = nil) throws(RenderingError) -> any MTLTexture {
        let width = rowWidth ?? min(samples.count, device.maximumTexture2DExtent)
        let height = width > 0 ? 1 + (samples.count - 1) / width : 0
        try RenderingError.require(!samples.isEmpty && width > 0 && width <= samples.count && height <= Int.max / width, .parameters)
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

    static func texture(on device: any MTLDevice, width: Int, height: Int, format: MTLPixelFormat, storage: MTLStorageMode, usage: MTLTextureUsage) throws(RenderingError) -> any MTLTexture {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: width, height: height, mipmapped: false)
        descriptor.storageMode = storage
        descriptor.usage = usage
        return try device.texture(descriptor)
    }

    // --- [VALIDATION]

    static func match(_ inputs: [any MTLTexture], _ target: any MTLTexture, sampling tables: [any MTLTexture] = [], type: MTLTextureType = .type2D) throws(RenderingError) {
        try requireMatchingExtent(inputs, target, sampling: tables, type: type)
        try requireDisjoint(inputs + tables, from: target)
    }

    static func requireMatchingExtent(_ inputs: [any MTLTexture], _ target: any MTLTexture, sampling tables: [any MTLTexture] = [], type: MTLTextureType = .type2D) throws(RenderingError) {
        try requireCompatible(inputs + tables, target, type: type)
        try RenderingError.require(inputs.allSatisfy { input in input.width == target.width && input.height == target.height && input.arrayLength == target.arrayLength }, .matchingExtent)
    }

    static func requireCompatible(_ inputs: [any MTLTexture], _ target: any MTLTexture, type: MTLTextureType = .type2D) throws(RenderingError) {
        try RenderingError.require(target.textureType == type && inputs.allSatisfy { $0.textureType == type }, .textureType(type))
        try RenderingError.require(inputs.allSatisfy { input in input.device === target.device }, .sameDevice)
    }

    static func requireDisjoint(_ inputs: [any MTLTexture], from target: any MTLTexture) throws(RenderingError) {
        try RenderingError.require(!inputs.contains { StorageIdentity.overlaps($0, target) }, .disjointStorage)
    }

    static func requireWork(_ samples: Int, into target: any MTLTexture, limit: Int = dispatchWorkLimit) throws(RenderingError) {
        let work = samples.multipliedReportingOverflow(by: target.width * target.height * target.arrayLength)
        try RenderingError.require(!work.overflow && work.partialValue <= limit, .capacity(work.partialValue, limit: limit))
    }

    // --- [KERNELS]

    static func attach<T>(_ parameters: T, _ resources: [(WritableKeyPath<T, metal_table_texture>, (any MTLTexture)?)]) -> T {
        var record = parameters
        resources.forEach { field, texture in record[keyPath: field] = .init(handle: texture?.gpuResourceID._impl ?? 0) }
        return record
    }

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
        return Pass(function, bindings: Pass.bindings([target] + outputs + inputs, buffers: arguments), library: .rendering, grid: grid)
    }
}
