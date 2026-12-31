@unsafe @preconcurrency public import Metal

// --- [TYPES] ---------------------------------------------------------------------------

public enum BufferBinding: Sendable {
    case address(MTLGPUAddress, attributeStride: Int? = nil)
    case buffer(any MTLBuffer, offset: Int = 0, attributeStride: Int? = nil)
    case resource(MTLResourceID)

    fileprivate var attributeStride: Int? {
        switch self {
        case .address(_, let stride), .buffer(_, _, let stride): stride
        case .resource: nil
        }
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
    ) throws(RenderingError) -> any MTL4ArgumentTable {
        let outside = buffers.firstIndex { binding in
            switch binding {
            case .address(_, let stride?) where stride <= 0, .buffer(_, _, let stride?) where stride <= 0: true
            case .buffer(let buffer, let offset, _): !(0..<buffer.length ~= offset)
            case .address, .resource: false
            }
        }
        try RenderingError.require(outside == nil, .argument(.buffer(outside ?? 0)))
        let local = buffers.allSatisfy { binding in
            switch binding {
            case .buffer(let buffer, _, _): buffer.device === device
            case .address, .resource: true
            }
        }
        try RenderingError.require(local && textures.allSatisfy { texture in texture == nil || texture?.device === device }, .sameDevice)
        try RenderingError.require(samplers.allSatisfy { sampler in sampler == nil || sampler?.device === device }, .sameDevice)
        let slots = SIMD3(buffers.count, textures.count, samplers.count)
        let strides = buffers.indices.reduce(UInt32.zero) { mask, index in buffers[index].attributeStride == nil ? mask : mask | (1 << index) }
        let table = try acquire(Layout(slots: slots, stages: 0, strides: strides, bindings: []))
        buffers.enumerated().forEach { index, binding in binding.bind(to: table, at: index, retaining: &residency) }
        textures.enumerated().forEach { index, texture in
            texture.map { residency.retain($0) }
            table.setTexture(texture?.gpuResourceID ?? MTLResourceID(), index: index)
        }
        samplers.enumerated().forEach { index, sampler in
            sampler.map { residency.retain(object: $0) }
            table.setSamplerState(sampler?.gpuResourceID ?? MTLResourceID(), index: index)
        }
        return table
    }

    mutating func acquire(_ layout: Layout) throws(RenderingError) -> any MTL4ArgumentTable {
        let slots = layout.slots
        try RenderingError.require(all(slots .<= Self.limits), .parameters)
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
