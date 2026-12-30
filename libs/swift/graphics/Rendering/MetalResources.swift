internal import Containers
internal import Foundation
package import IOSurface
@unsafe @preconcurrency public import Metal
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

private struct DepthKey: Hashable {
    let device: ObjectIdentifier
    let compare: MTLCompareFunction
    let writes: Bool
}

// --- [VALUES] --------------------------------------------------------------------------

private let compilers = Mutex(BoundedCache<ObjectIdentifier, any MTL4Compiler>())

private let depthStates = Mutex(BoundedCache<DepthKey, any MTLDepthStencilState>())

// --- [OPERATIONS] ----------------------------------------------------------------------

extension MTLDevice {
    func sharedCompiler() throws(RenderingError) -> any MTL4Compiler {
        try compilers.value(forKey: ObjectIdentifier(self)) { () throws(RenderingError) in
            let descriptor = MTL4CompilerDescriptor()
            descriptor.label = "Rendering.Compiler"
            let refusal: (NSError) -> RenderingError = { error in .creationFailed(.compiler, error) }
            return try RenderingError.bridging(as: refusal) { try makeCompiler(descriptor: descriptor) }
        }
    }
}

extension MTLDevice {
    package func depthStencilState(_ compare: MTLCompareFunction, writes: Bool = false) throws(RenderingError) -> any MTLDepthStencilState {
        try depthStates.value(forKey: DepthKey(device: ObjectIdentifier(self), compare: compare, writes: writes)) { () throws(RenderingError) in
            let descriptor = MTLDepthStencilDescriptor()
            (descriptor.depthCompareFunction, descriptor.isDepthWriteEnabled) = (compare, writes)
            return switch makeDepthStencilState(descriptor: descriptor) {
            case let state?: state
            case nil: throw .unavailable(.depthStencilState)
            }
        }
    }
}

extension MTL4RenderPassDescriptor {
    public static func color(
        _ target: any MTLTexture, load: MTLLoadAction, clear: MTLClearColor = MTLClearColorMake(0, 0, 0, 0), resolvingTo resolve: (any MTLTexture)? = nil
    ) -> sending MTL4RenderPassDescriptor {
        let descriptor = MTL4RenderPassDescriptor()
        descriptor.colorAttachments[0]?.texture = target
        descriptor.colorAttachments[0]?.resolveTexture = resolve
        descriptor.colorAttachments[0]?.loadAction = load
        descriptor.colorAttachments[0]?.storeAction = resolve == nil ? .store : .multisampleResolve
        descriptor.colorAttachments[0]?.clearColor = clear
        return descriptor
    }
}

extension MTLDevice {
    public var maximumTexture2DExtent: Int { supportsFamily(.apple10) ? 32_768 : 16_384 }

    package func buffer<Element: BitwiseCopyable>(of _: Element.Type, count: Int, options: MTLResourceOptions = .storageModePrivate, label: String? = nil) throws(RenderingError) -> any MTLBuffer {
        let stride = MemoryLayout<Element>.stride
        let limit = maxBufferLength / stride
        try RenderingError.require(count > 0 && count <= limit, .capacity(count, limit: limit))
        let length = count * stride
        return try allocated(makeBuffer(length: length, options: options), .buffer(bytes: length), label: label)
    }

    package func buffer<Value: BitwiseCopyable>(copying value: Value, label: String? = nil) throws(RenderingError) -> any MTLBuffer {
        let held: [1 of Value] = [value]
        return try buffer(copying: held.span, label: label)
    }

    package func buffer<Element: BitwiseCopyable>(copying values: Span<Element>, label: String? = nil) throws(RenderingError) -> any MTLBuffer {
        switch values.isEmpty {
        case true: return try buffer(of: Element.self, count: 1, options: .storageModeShared, label: label)
        case false:
            let stride = MemoryLayout<Element>.stride
            let limit = maxBufferLength / stride
            try RenderingError.require(values.count <= limit, .capacity(values.count, limit: limit))
            let length = values.count * stride
            let result = values.withUnsafeBytes { bytes in unsafe bytes.baseAddress.flatMap { address in unsafe makeBuffer(bytes: address, length: length, options: .storageModeShared) } }
            return try allocated(result, .buffer(bytes: length), label: label)
        }
    }

    package func texture(_ descriptor: MTLTextureDescriptor, over plane: (surface: IOSurfaceRef, index: Int)? = nil, label: String? = nil) throws(RenderingError) -> any MTLTexture {
        let extent = max(descriptor.width, descriptor.height)
        try RenderingError.require(min(descriptor.width, descriptor.height, descriptor.depth) > 0, .parameters)
        try RenderingError.require(descriptor.textureType != .type2D || extent <= maximumTexture2DExtent, .capacity(extent, limit: maximumTexture2DExtent))
        let texture: (any MTLTexture)? =
            switch plane {
            case (let surface, let index)?: makeTexture(descriptor: descriptor, iosurface: surface, plane: index)
            case nil: makeTexture(descriptor: descriptor)
            }
        return try allocated(texture, .texture(width: descriptor.width, height: descriptor.height), label: label)
    }

    package func heap(bytes: Int, label: String? = nil) throws(RenderingError) -> any MTLHeap {
        let descriptor = MTLHeapDescriptor()
        (descriptor.type, descriptor.storageMode, descriptor.size) = (.placement, .private, bytes)
        switch makeHeap(descriptor: descriptor) {
        case let heap?:
            heap.label = label
            return heap
        case nil: throw .unavailable(.heap(bytes: bytes))
        }
    }

    private func allocated<Resource: MTLResource>(_ resource: Resource?, _ failure: RenderingError.Resource, label: String?) throws(RenderingError) -> Resource {
        resource?.label = label
        return switch resource {
        case let resource?: resource
        case nil: throw .unavailable(failure)
        }
    }
}

extension MTLTexture {
    package func rgba32FloatTexels(slice: Int = 0, level: Int = 0) -> [SIMD4<Float>] {
        let (width, height) = (max(1, self.width >> level), max(1, self.height >> level))
        return unsafe Array(unsafeUninitializedCapacity: width * height) { texels, count in
            unsafe getBytes(
                texels.baseAddress.unsafelyUnwrapped, bytesPerRow: width * MemoryLayout<SIMD4<Float>>.stride, bytesPerImage: 0, from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: level,
                slice: slice)
            count = texels.count
        }
    }
}

extension SIMD where Scalar: FloatingPoint { package var isFinite: Bool { indices.allSatisfy { lane in self[lane].isFinite } } }
