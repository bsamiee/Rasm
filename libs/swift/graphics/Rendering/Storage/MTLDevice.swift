internal import Containers
internal import Encoding
internal import Foundation
package import IOSurface
@unsafe @preconcurrency public import Metal
internal import ShadingLayout
internal import Synchronization

// --- [VALUES] --------------------------------------------------------------------------

private let compilers = Mutex(BoundedCache<ObjectIdentifier, any MTL4Compiler>())
private let depthStates = Mutex(BoundedCache<DepthKey, any MTLDepthStencilState>())

// --- [TYPES] ---------------------------------------------------------------------------

private struct DepthKey: Hashable {
    let device: ObjectIdentifier
    let compare: MTLCompareFunction
    let writes: Bool
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension MTLDevice {

    // --- [COMPILERS]

    func sharedCompiler() throws(RenderingError) -> any MTL4Compiler {
        try compilers.value(forKey: ObjectIdentifier(self)) { () throws(RenderingError) in try compiler(labeled: String(describing: (any MTL4Compiler).self)) }
    }

    func compiler(labeled label: String, recording serializer: (any MTL4PipelineDataSetSerializer)? = nil) throws(RenderingError) -> any MTL4Compiler {
        let descriptor = MTL4CompilerDescriptor()
        (descriptor.label, descriptor.pipelineDataSetSerializer) = (label, serializer)
        return try RenderingError.bridging(as: { error in .creationFailed(.compiler, error) }, { try makeCompiler(descriptor: descriptor) })
    }

    func pipelineSerializer(capturing configuration: MTL4PipelineDataSetSerializerConfiguration) -> any MTL4PipelineDataSetSerializer {
        let descriptor = MTL4PipelineDataSetSerializerDescriptor()
        descriptor.configuration = configuration
        return makePipelineDataSetSerializer(descriptor: descriptor)
    }

    // --- [DEPTH_STENCIL]

    package func depthStencilState(_ compare: MTLCompareFunction, writes: Bool = false) throws(RenderingError) -> any MTLDepthStencilState {
        try depthStates.value(forKey: DepthKey(device: ObjectIdentifier(self), compare: compare, writes: writes)) { () throws(RenderingError) in
            let descriptor = MTLDepthStencilDescriptor()
            (descriptor.depthCompareFunction, descriptor.isDepthWriteEnabled) = (compare, writes)
            return try RenderingError.require(makeDepthStencilState(descriptor: descriptor), or: .unavailable(.depthStencilState))
        }
    }

    // --- [RESOURCES]

    public var maximumTexture2DExtent: Int { supportsFamily(.apple10) ? 32_768 : 16_384 }

    package func buffer<Element: BitwiseCopyable>(of _: Element.Type, count: Int, options: MTLResourceOptions = .storageModePrivate, label: String? = nil) throws(RenderingError) -> any MTLBuffer {
        let stride = MemoryLayout<Element>.stride
        let limit = maxBufferLength / stride
        try RenderingError.require(count > 0 && count <= limit, .capacity(count, limit: limit))
        let length = count * stride
        return try allocated(makeBuffer(length: length, options: options), .buffer(bytes: length), label: label)
    }

    package func buffer<Value: BitwiseCopyable>(copying value: Value, label: String? = nil) throws(RenderingError) -> any MTLBuffer { try buffer(copying: Span(ofOne: value), label: label) }

    package func buffer<Element: BitwiseCopyable>(copying values: Span<Element>, label: String? = nil) throws(RenderingError) -> any MTLBuffer {
        let made = try buffer(of: Element.self, count: max(values.count, 1), options: .storageModeShared, label: label)
        unsafe RecordLayout.copy(values, into: UnsafeMutableRawBufferPointer(start: made.contents(), count: values.count * MemoryLayout<Element>.stride))
        return made
    }

    package func texture(_ descriptor: MTLTextureDescriptor, over plane: (surface: IOSurfaceRef, index: Int)? = nil, label: String? = nil) throws(RenderingError) -> any MTLTexture {
        let extent = max(descriptor.width, descriptor.height)
        try RenderingError.require(min(descriptor.width, descriptor.height, descriptor.depth) > 0, .parameters)
        try RenderingError.require(descriptor.textureType != .type2D || extent <= maximumTexture2DExtent, .capacity(extent, limit: maximumTexture2DExtent))
        let isPlain: Bool = descriptor.usage.isDisjoint(with: [.shaderWrite, .shaderAtomic, .pixelFormatView]) && descriptor.storageMode == .private && plane == nil
        let isFlat: Bool = ![.type1D, .type1DArray, .typeTextureBuffer].contains(descriptor.textureType)
        try RenderingError.require(descriptor.compressionType != .lossy || isPlain && isFlat && supportsFamily(.apple8), .parameters)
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
        let heap = try RenderingError.require(makeHeap(descriptor: descriptor), or: .unavailable(.heap(bytes: bytes)))
        heap.label = label
        return heap
    }

    private func allocated<Resource: MTLResource>(_ resource: Resource?, _ failure: RenderingError.Resource, label: String?) throws(RenderingError) -> Resource {
        resource?.label = label
        return try RenderingError.require(resource, or: .unavailable(failure))
    }
}

extension MTLPixelFormat {
    var supportsAtomics: Bool { [.r32Uint, .rg32Uint].contains(self) }

    package func canFilter(on device: any MTLDevice) -> Bool {
        let layout = imaging_pixel_layout(format: self, options: [])
        return layout.channels != 3 && layout.sampled == .float && (layout.component != .float || device.supports32BitFloatFiltering)
    }
}
