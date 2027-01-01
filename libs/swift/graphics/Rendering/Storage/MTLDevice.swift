internal import Containers
internal import Encoding
public import IOSurface
@unsafe @preconcurrency public import Metal
package import ShadingLayout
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

    public func depthStencilState(_ compare: MTLCompareFunction, writes: Bool = false) throws(RenderingError) -> any MTLDepthStencilState {
        try depthStates.value(forKey: DepthKey(device: ObjectIdentifier(self), compare: compare, writes: writes)) { () throws(RenderingError) in
            let descriptor = MTLDepthStencilDescriptor()
            (descriptor.depthCompareFunction, descriptor.isDepthWriteEnabled) = (compare, writes)
            return try RenderingError.require(makeDepthStencilState(descriptor: descriptor), or: .unavailable(.depthStencilState))
        }
    }

    // --- [RESOURCES]

    public var maximumTexture2DExtent: Int { imaging_pixel_block.maximumTextureWidth(on: self, type: .type2D) }

    func bufferLength<Element>(of _: Element.Type, count: Int) throws(RenderingError) -> Int {
        let stride = MemoryLayout<Element>.stride
        let limit = maxBufferLength / stride
        try RenderingError.require(count > 0 && count <= limit, .capacity(count, limit: limit))
        return count * stride
    }

    public func buffer<Element>(of type: Element.Type, count: Int, options: MTLResourceOptions = .storageModePrivate, label: String? = nil) throws(RenderingError) -> any MTLBuffer {
        let length = try bufferLength(of: type, count: count)
        return try allocated(makeBuffer(length: length, options: options), .buffer(bytes: length), label: label)
    }

    public func buffer<Row: BitwiseCopyable>(packing rows: some Collection<Row>, label: String? = nil) throws(RenderingError) -> any MTLBuffer {
        try buffer(writing: rows.count, as: Row.self, label: label) { output in rows.forEach { row in output.append(row) } }
    }

    public func buffer<Row: BitwiseCopyable>(
        writing count: Int, as type: Row.Type, label: String? = nil, _ fill: (inout OutputSpan<Row>) throws(RenderingError) -> Void
    ) throws(RenderingError) -> any MTLBuffer {
        let allocation = try buffer(of: type, count: count, options: .storageModeShared, label: label)
        try unsafe allocation.initialize(as: type, fill)
        return allocation
    }

    public func buffer<Value: BitwiseCopyable>(copying value: borrowing Value, label: String? = nil) throws(RenderingError) -> any MTLBuffer { try buffer(copying: Span(ofOne: value), label: label) }

    public func buffer<Element: BitwiseCopyable>(copying values: Span<Element>, label: String? = nil) throws(RenderingError) -> any MTLBuffer {
        let made = try buffer(of: Element.self, count: max(values.count, 1), options: .storageModeShared, label: label)
        unsafe RecordLayout.copy(values, into: UnsafeMutableRawBufferPointer(start: made.contents(), count: values.count * MemoryLayout<Element>.stride))
        return made
    }

    public func texture<Element: BitwiseCopyable>(copying values: Span<Element>, width: Int, height: Int, format: MTLPixelFormat, label: String? = nil) throws(RenderingError) -> any MTLTexture {
        try format.requireTexel(Element.self)
        try RenderingError.require(width > 0 && height > 0 && height <= values.count / width, .region)
        let descriptor = MTLTextureDescriptor.plane(format, over: SIMD2(width, height), usage: .shaderRead)
        descriptor.storageMode = .shared
        let made = try texture(descriptor, label: label)
        try made.replace(texels: values)
        return made
    }

    public func texture(_ descriptor: MTLTextureDescriptor, over plane: (surface: IOSurfaceRef, index: Int)? = nil, label: String? = nil) throws(RenderingError) -> any MTLTexture {
        let extent = max(descriptor.width, descriptor.height, descriptor.depth)
        let limit = imaging_pixel_block.maximumTextureWidth(on: self, type: descriptor.textureType)
        try RenderingError.require(min(descriptor.width, descriptor.height, descriptor.depth, descriptor.arrayLength, descriptor.mipmapLevelCount, descriptor.sampleCount) > 0, .parameters)
        try RenderingError.require(extent <= limit, .capacity(extent, limit: limit))
        let format = descriptor.pixelFormat
        try RenderingError.require(format != .invalid && format.layout.supports(descriptor.textureType, usage: descriptor.usage), .pixelFormat(format))
        try RenderingError.require(plane.map { surface, index in (0..<max(IOSurfaceGetPlaneCount(surface), 1)).contains(index) } ?? true, .region)
        let isPlain = descriptor.storageMode == .private && descriptor.allowGPUOptimizedContents && plane == nil && descriptor.usage.isDisjoint(with: [.shaderWrite, .shaderAtomic, .pixelFormatView])
        let isFlat: Bool = ![.type1D, .type1DArray, .typeTextureBuffer].contains(descriptor.textureType)
        try RenderingError.require(descriptor.compressionType != .lossy || isPlain && isFlat && supportsFamily(.apple8), .parameters)
        let texture: (any MTLTexture)? =
            switch plane {
            case (let surface, let index)?: makeTexture(descriptor: descriptor, iosurface: surface, plane: index)
            case nil: makeTexture(descriptor: descriptor)
            }
        return try allocated(texture, .texture(width: descriptor.width, height: descriptor.height), label: label)
    }

    public func heap(bytes: Int, label: String? = nil) throws(RenderingError) -> any MTLHeap {
        try RenderingError.require(bytes > 0, .parameters)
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
    package var layout: imaging_pixel_layout { imaging_pixel_layout(format: self, options: []) }

    func requireTexel<Element: BitwiseCopyable>(_: Element.Type) throws(RenderingError) {
        let block = layout.block
        try RenderingError.require(block.width == 1 && block.height == 1 && block.bytes == MemoryLayout<Element>.stride, .pixelFormat(self))
    }

    public func canFilter(on device: any MTLDevice) -> Bool {
        let pixel = layout
        return !pixel.requiresTextureBuffer && pixel.sampled == .float && (pixel.component != .float || device.supports32BitFloatFiltering)
    }
}

extension imaging_pixel_layout {
    var requiresTextureBuffer: Bool { channels == 3 }

    func supports(_ type: MTLTextureType, usage: MTLTextureUsage) -> Bool { !requiresTextureBuffer || type == .typeTextureBuffer && !usage.contains(.shaderWrite) }
}
