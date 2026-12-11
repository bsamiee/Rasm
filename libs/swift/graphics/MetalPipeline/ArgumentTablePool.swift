@unsafe @preconcurrency public import Metal

// --- [MODELS] --------------------------------------------------------------------------

public struct ArgumentTableSizes: Hashable, Sendable {
    public static let maxBuffers = 31
    public static let maxTextures = 128
    public static let maxSamplers = 16

    public let buffers: Int
    public let textures: Int
    public let samplers: Int

    public init(buffers: Int = 0, textures: Int = 0, samplers: Int = 0) {
        self.buffers = min(max(buffers, 0), Self.maxBuffers)
        self.textures = min(max(textures, 0), Self.maxTextures)
        self.samplers = min(max(samplers, 0), Self.maxSamplers)
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

public struct ArgumentTableWriter: ~Copyable, ~Sendable {
    public let table: any MTL4ArgumentTable

    public init(table: any MTL4ArgumentTable) {
        self.table = table
    }

    public func setAddress(_ gpuAddress: MTLGPUAddress, at index: Int) {
        table.setAddress(gpuAddress, index: index)
    }

    public func setAddress(_ gpuAddress: MTLGPUAddress, attributeStride: Int, at index: Int) {
        table.setAddress(gpuAddress, attributeStride: attributeStride, index: index)
    }

    public func setResource(_ resourceID: MTLResourceID, atBufferIndex index: Int) {
        table.setResource(resourceID, bufferIndex: index)
    }

    public func setTexture(_ resourceID: MTLResourceID, at index: Int) {
        table.setTexture(resourceID, index: index)
    }

    public func setTexture(_ texture: any MTLTexture, at index: Int, residency: inout RecordingResidency) {
        residency.retain(texture)
        setTexture(texture.gpuResourceID, at: index)
    }

    public func setBuffer(_ buffer: any MTLBuffer, at index: Int, residency: inout RecordingResidency, offset: Int = 0) {
        precondition(offset >= 0 && offset <= buffer.length)
        residency.retain(buffer)
        setAddress(buffer.gpuAddress + UInt64(offset), at: index)
    }

    public func setSamplerState(_ resourceID: MTLResourceID, at index: Int) {
        table.setSamplerState(resourceID, index: index)
    }

    public func setSamplerState(_ sampler: any MTLSamplerState, at index: Int, residency: inout RecordingResidency) {
        residency.retain(sampler: sampler)
        setSamplerState(sampler.gpuResourceID, at: index)
    }
}

public struct ArgumentTablePool: ~Copyable, Sendable {
    // --- [STATE]

    private let device: any MTLDevice
    private var available: [ArgumentTableSizes: [any MTL4ArgumentTable]] = [:]
    private var inUse: [(sizes: ArgumentTableSizes, table: any MTL4ArgumentTable)] = []

    public init(device: any MTLDevice) {
        self.device = device
    }

    // --- [POOLING]

    public var activeTables: [any MTL4ArgumentTable] {
        inUse.map(\.table)
    }

    public mutating func acquire(sizes: ArgumentTableSizes) throws(MetalPipelineError) -> any MTL4ArgumentTable {
        let recycled: (any MTL4ArgumentTable)? = available[sizes]?.popLast()
        if let recycled {
            Self.clear(recycled, sizes: sizes)
        }
        let table: any MTL4ArgumentTable =
            switch recycled {
                case .some(let existing): existing
                case .none: try makeTable(sizes: sizes)
            }
        inUse.append((sizes: sizes, table: table))
        return table
    }

    public mutating func reset() {
        for entry in inUse {
            available[entry.sizes, default: []].append(entry.table)
        }
        inUse.removeAll(keepingCapacity: true)
    }

    private func makeTable(sizes: ArgumentTableSizes) throws(MetalPipelineError) -> any MTL4ArgumentTable {
        let descriptor = MTL4ArgumentTableDescriptor()
        descriptor.maxBufferBindCount = sizes.buffers
        descriptor.maxTextureBindCount = sizes.textures
        descriptor.maxSamplerStateBindCount = sizes.samplers
        descriptor.initializeBindings = true
        return try mapMetalError(subject: "ArgumentTablePool", { error in .resourceCreationFailed("MTL4ArgumentTable: \(error.localizedDescription)") }) {
            try device.makeArgumentTable(descriptor: descriptor)
        }
    }

    private static func clear(_ table: any MTL4ArgumentTable, sizes: ArgumentTableSizes) {
        for index in 0..<sizes.buffers {
            table.setAddress(0, index: index)
        }
        for index in 0..<sizes.textures {
            table.setTexture(MTLResourceID(), index: index)
        }
        for index in 0..<sizes.samplers {
            table.setSamplerState(MTLResourceID(), index: index)
        }
    }
}
