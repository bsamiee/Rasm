internal import Encoding
@unsafe @preconcurrency public import Metal

// --- [TYPES] ---------------------------------------------------------------------------

public enum BufferBinding: Sendable {
    case address(MTLGPUAddress, attributeStride: Int? = nil)
    case buffer(any MTLBuffer, offset: Int = 0, attributeStride: Int? = nil)
    case resource(MTLResourceID)

    fileprivate func strideMask(at index: Int, on device: any MTLDevice) throws(RenderingError) -> UInt32 {
        let stride: Int?
        switch self {
        case .resource: return 0
        case .address(_, let value): stride = value
        case .buffer(let buffer, let offset, let value):
            try RenderingError.require(buffer.device === device, .sameDevice)
            try RenderingError.require(0..<buffer.length ~= offset && UInt64(offset) <= MTLGPUAddress.max - buffer.gpuAddress, .argument(.buffer(index)))
            stride = value
        }
        return try stride.map { value throws(RenderingError) in
            try RenderingError.require(value > 0, .argument(.buffer(index)))
            return 1 << index
        } ?? 0
    }

    func bind(to table: any MTL4ArgumentTable, at index: Int, retaining residency: inout RecordingResidency) {
        switch self {
        case .address(let address, let stride): table.setAddress(address, stride: stride, index: index)
        case .buffer(let buffer, let offset, let stride):
            residency.retain(buffer)
            table.setAddress(buffer.gpuAddress + UInt64(offset), stride: stride, index: index)
        case .resource(let resource): table.setResource(resource, bufferIndex: index)
        }
    }
}

public struct ArgumentTablePool: ~Copyable, Sendable {
    static let limits = SIMD3(31, 128, 16)

    struct Layout: Hashable, Sendable {
        let slots: SIMD3<Int>
        let stages: MTLStages.RawValue
        let strides: UInt32
        let bindings: Set<Pass.Binding>
    }

    private let device: any MTLDevice
    private var tables: FramePool<Layout, any MTL4ArgumentTable>

    public init(device: any MTLDevice, idleFrames: Int = ScratchArena.Configuration.standard.idleFrameRetention) {
        self.device = device
        tables = FramePool(idleFrames: idleFrames)
    }

    public mutating func acquire(
        residency: inout RecordingResidency, buffers: [BufferBinding] = [], textures: [(any MTLTexture)?] = [], samplers: [(any MTLSamplerState)?] = []
    ) throws(RenderingError) -> any MTL4ArgumentTable { try acquire(residency: &residency, buffers: buffers.span, textures: textures.span, samplers: samplers.span) }

    public mutating func acquire(
        residency: inout RecordingResidency, buffers: Span<BufferBinding>, textures: Span<(any MTLTexture)?> = Span(), samplers: Span<(any MTLSamplerState)?> = Span()
    ) throws(RenderingError) -> any MTL4ArgumentTable { try acquire(residency: &residency, buffers: buffers, textures: textures, samplers: samplers) { _ in } }

    mutating func acquire(
        residency: inout RecordingResidency, buffers: Span<BufferBinding>, textures: Span<(any MTLTexture)?>, samplers: Span<(any MTLSamplerState)?>, mapping: (any MTLTexture) -> Void
    ) throws(RenderingError) -> any MTL4ArgumentTable {
        let slots = SIMD3(buffers.count, textures.count, samplers.count)
        try RenderingError.require(all(slots .<= Self.limits), .parameters)
        let strides = try buffers.indices.folded(from: UInt32.zero) { mask, index throws(RenderingError) in try mask | buffers[index].strideMask(at: index, on: device) }
        try RenderingError.require(textures.indices.allSatisfy { index in textures[index].map { $0.device === device } ?? true }, .sameDevice)
        try RenderingError.require(samplers.indices.allSatisfy { index in samplers[index].map { $0.device === device } ?? true }, .sameDevice)
        let table = try acquire(Layout(slots: slots, stages: 0, strides: strides, bindings: []))
        residency.retain(table)
        buffers.indices.forEach { index in buffers[index].bind(to: table, at: index, retaining: &residency) }
        textures.indices.forEach { index in
            let id = textures[index].map { texture in
                residency.retain(texture)
                mapping(texture)
                return texture.gpuResourceID
            }
            table.setTexture(id ?? MTLResourceID(), index: index)
        }
        samplers.indices.forEach { index in
            let id = samplers[index].map { sampler in
                residency.retain(object: sampler)
                return sampler.gpuResourceID
            }
            table.setSamplerState(id ?? MTLResourceID(), index: index)
        }
        return table
    }

    mutating func acquire(_ layout: Layout) throws(RenderingError) -> any MTL4ArgumentTable {
        let slots = layout.slots
        try RenderingError.require(all(slots .>= .zero) && all(slots .<= Self.limits), .parameters)
        let shared = layout.stages != 0
        return try tables.lend(layout, shared: shared) { [device] () throws(RenderingError) in
            try RenderingError.bridging(as: { error in .creationFailed(.argumentTable, error) }) {
                let descriptor = MTL4ArgumentTableDescriptor()
                (descriptor.maxBufferBindCount, descriptor.maxTextureBindCount, descriptor.maxSamplerStateBindCount) = (slots.x, slots.y, slots.z)
                (descriptor.initializeBindings, descriptor.supportAttributeStrides) = (shared, layout.strides != 0)
                return try device.makeArgumentTable(descriptor: descriptor)
            }
        }
    }

    public mutating func reset() { tables.beginFrame() }

    mutating func discardFrame() { tables.discardFrame() }

    mutating func removeAll() { tables.removeAll() }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension MTL4ArgumentTable {
    fileprivate func setAddress(_ address: MTLGPUAddress, stride: Int?, index: Int) {
        switch stride {
        case let stride?: setAddress(address, attributeStride: stride, index: index)
        case nil: setAddress(address, index: index)
        }
    }
}
