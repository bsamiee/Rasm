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
            case .address(_, let stride?) where stride <= 0, .buffer(_, _, let stride?) where stride <= 0: true
            case .buffer(let buffer, let offset, _): !(0..<buffer.length ~= offset)
            case .address, .resource: false
            }
        }
        try RenderingError.require(outside == nil, .argument(.buffer(outside ?? 0)))
        let table = try acquire(SIMD3(buffers.count, textures.count, samplers.count), stages: [], strides: buffers.contains { binding in binding.attributeStride != nil })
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

    mutating func acquire(_ slots: SIMD3<Int>, stages: MTLStages, strides: Bool = false) throws(RenderingError) -> any MTL4ArgumentTable {
        try tables.lend(SIMD4(slots, Int(truncatingIfNeeded: stages.rawValue) << 1 | (strides ? 1 : 0)), shared: !stages.isEmpty) { [device] () throws(RenderingError) in
            try RenderingError.bridging(as: { error in .creationFailed(.argumentTable, error) }) {
                let descriptor = MTL4ArgumentTableDescriptor()
                (descriptor.maxBufferBindCount, descriptor.maxTextureBindCount, descriptor.maxSamplerStateBindCount) = (slots.x, slots.y, slots.z)
                (descriptor.initializeBindings, descriptor.supportAttributeStrides) = (!stages.isEmpty, strides)
                return try device.makeArgumentTable(descriptor: descriptor)
            }
        }
    }

    public mutating func reset() { tables.beginFrame() }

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
