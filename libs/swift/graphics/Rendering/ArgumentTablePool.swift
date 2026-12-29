@unsafe @preconcurrency public import Metal

// --- [TYPES] ---------------------------------------------------------------------------

public enum BufferBinding: Sendable {
    case address(MTLGPUAddress)
    case buffer(any MTLBuffer, offset: Int = 0)
    case resource(MTLResourceID)
}

public struct ArgumentTablePool: ~Copyable, Sendable {
    private let device: any MTLDevice
    private var tables: FramePool<SIMD4<Int>, any MTL4ArgumentTable>

    public init(device: any MTLDevice, idleFrames: Int = ScratchArena.Configuration.standard.idleFrameRetention) {
        self.device = device
        tables = FramePool(idleFrames: idleFrames)
    }

    public mutating func acquire(
        residency: inout RecordingResidency, buffers: [BufferBinding] = [], textures: [(any MTLTexture)?] = [], samplers: [(any MTLSamplerState)?] = []
    ) throws(RenderingError) -> any MTL4ArgumentTable {
        let outside = buffers.firstIndex { binding in
            switch binding {
            case .buffer(let buffer, let offset): !(0..<buffer.length ~= offset)
            case .address, .resource: false
            }
        }
        try RenderingError.require(outside == nil, .argument(.buffer(outside ?? 0)))
        let table = try acquire(SIMD3(buffers.count, textures.count, samplers.count), stages: [])
        buffers.enumerated().forEach { index, binding in
            switch binding {
            case .address(let address): table.setAddress(address, index: index)
            case .buffer(let buffer, let offset):
                residency.retain(buffer)
                table.setAddress(buffer.gpuAddress + UInt64(offset), index: index)
            case .resource(let resource): table.setResource(resource, bufferIndex: index)
            }
        }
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

    mutating func acquire(_ slots: SIMD3<Int>, stages: MTLStages) throws(RenderingError) -> any MTL4ArgumentTable {
        try tables.lend(SIMD4(slots, Int(truncatingIfNeeded: stages.rawValue)), shared: !stages.isEmpty) { [device] () throws(RenderingError) in
            try RenderingError.bridging(as: { error in .creationFailed(.argumentTable, error) }) {
                let descriptor = MTL4ArgumentTableDescriptor()
                (descriptor.maxBufferBindCount, descriptor.maxTextureBindCount, descriptor.maxSamplerStateBindCount) = (slots.x, slots.y, slots.z)
                descriptor.initializeBindings = !stages.isEmpty
                return try device.makeArgumentTable(descriptor: descriptor)
            }
        }
    }

    public mutating func reset() { tables.beginFrame() }

    mutating func removeAll() { tables.removeAll() }
}
