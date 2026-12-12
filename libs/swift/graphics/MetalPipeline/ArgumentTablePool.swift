public import Errors
@unsafe @preconcurrency public import Metal

// --- [TYPES] ---------------------------------------------------------------------------

public enum BufferBinding: Sendable {
    case address(MTLGPUAddress)
    case buffer(any MTLBuffer, offset: Int = 0)
    case resource(MTLResourceID)
}

// --- [SERVICES] ------------------------------------------------------------------------

public struct ArgumentTablePool: ~Copyable, Sendable {
    private let device: any MTLDevice
    private var idle: [SIMD3<Int>: [any MTL4ArgumentTable]] = [:]
    private var bound: [(slots: SIMD3<Int>, table: any MTL4ArgumentTable)] = []

    public init(device: any MTLDevice) { self.device = device }

    public mutating func acquire(
        buffers: [BufferBinding] = [], textures: [(any MTLTexture)?] = [], samplers: [any MTLSamplerState] = [], residency: inout RecordingResidency
    ) throws(DomainError<MetalPipelineReason>) -> any MTL4ArgumentTable {
        let slots = SIMD3(buffers.count, textures.count, samplers.count)
        let table: any MTL4ArgumentTable =
            switch idle[slots]?.popLast() {
            case let recycled?: recycled
            case nil:
                try DomainError<MetalPipelineReason>.catching(subject: "ArgumentTablePool", as: { (error: any Error) in .resourceCreationFailed("MTL4ArgumentTable: \(error.localizedDescription)") }) {
                    let descriptor = MTL4ArgumentTableDescriptor()
                    descriptor.maxBufferBindCount = buffers.count
                    descriptor.maxTextureBindCount = textures.count
                    descriptor.maxSamplerStateBindCount = samplers.count
                    return try device.makeArgumentTable(descriptor: descriptor)
                }
            }
        bound.append((slots, table))
        residency.retain(table: table)
        residency.retain(textures.compactMap(\.self))
        buffers.enumerated().forEach { index, binding in
            switch binding {
            case .address(let address): table.setAddress(address, index: index)
            case .buffer(let buffer, let offset):
                precondition(0...buffer.length ~= offset)
                residency.retain(buffer)
                table.setAddress(buffer.gpuAddress + UInt64(offset), index: index)
            case .resource(let resource): table.setResource(resource, bufferIndex: index)
            }
        }
        textures.enumerated().forEach { index, texture in table.setTexture(texture?.gpuResourceID ?? MTLResourceID(), index: index) }
        samplers.enumerated().forEach { index, sampler in
            residency.retain(sampler: sampler)
            table.setSamplerState(sampler.gpuResourceID, index: index)
        }
        return table
    }

    public mutating func reset() { exchange(&bound, with: []).forEach { slots, table in idle[slots, default: []].append(table) } }
}
