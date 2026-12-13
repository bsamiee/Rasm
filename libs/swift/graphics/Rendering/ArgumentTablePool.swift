internal import Encoding
@unsafe @preconcurrency public import Metal

// --- [TYPES] ---------------------------------------------------------------------------

public enum BufferBinding: Sendable {
    case address(MTLGPUAddress)
    case buffer(any MTLBuffer, offset: Int = 0)
    case resource(MTLResourceID)

    package var allocation: (any MTLBuffer)? {
        switch self {
        case .buffer(let buffer, _): buffer
        case .address, .resource: nil
        }
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

public struct ArgumentTablePool: ~Copyable, Sendable {
    private struct Bucket {
        var tables: [any MTL4ArgumentTable] = []
        var next = 0
        var generation: UInt64 = 0

        mutating func acquire(in frame: UInt64, _ makeTable: () throws(MetalPipelineError) -> any MTL4ArgumentTable) throws(MetalPipelineError) -> any MTL4ArgumentTable {
            let index = generation == frame ? next : 0
            let table: any MTL4ArgumentTable
            switch index {
            case tables.endIndex:
                table = try makeTable()
                tables.append(table)
            default: table = tables[index]
            }
            generation = frame
            next = index + 1
            return table
        }
    }

    private let device: any MTLDevice
    private var buckets: [SIMD3<Int>: Bucket] = [:]
    private var generation: UInt64 = 0

    public init(device: any MTLDevice) { self.device = device }

    public mutating func acquire(
        residency: inout RecordingResidency, buffers: [BufferBinding] = [], textures: [(any MTLTexture)?] = [], samplers: [(any MTLSamplerState)?] = []
    ) throws(MetalPipelineError) -> any MTL4ArgumentTable {
        let invalidBinding =
            buffers.firstIndex { binding in
                switch binding {
                case .buffer(let buffer, let offset): buffer.device !== device || !(0..<buffer.length ~= offset)
                case .address, .resource: false
                }
            }.map { "Invalid Metal buffer or offset at slot \($0)" } ?? textures.firstIndex { $0.map { $0.device !== device } == true }.map { "Texture at slot \($0) belongs to another Metal device" }
            ?? samplers.firstIndex { $0.map { $0.device !== device } == true }.map { "Sampler at slot \($0) belongs to another Metal device" }
        switch invalidBinding {
        case let failure?: throw .init(subject: "ArgumentTablePool", reason: .invalidPassUsage(failure))
        case nil: ()
        }
        let slots = SIMD3(buffers.count, textures.count, samplers.count)
        let device = self.device
        let table = try buckets[slots, default: Bucket()].acquire(in: generation) { () throws(MetalPipelineError) in
            try MetalPipelineError.catching(subject: "ArgumentTablePool", as: { (error: any Error) in .resourceCreationFailed("MTL4ArgumentTable", cause: error as NSError) }) {
                let descriptor = MTL4ArgumentTableDescriptor()
                descriptor.maxBufferBindCount = slots.x
                descriptor.maxTextureBindCount = slots.y
                descriptor.maxSamplerStateBindCount = slots.z
                return try device.makeArgumentTable(descriptor: descriptor)
            }
        }
        residency.retain(table: table)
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
            switch texture {
            case let texture?:
                residency.retain(texture)
                table.setTexture(texture.gpuResourceID, index: index)
            case nil: table.setTexture(MTLResourceID(), index: index)
            }
        }
        samplers.enumerated().forEach { index, sampler in
            switch sampler {
            case let sampler?:
                residency.retain(sampler: sampler)
                table.setSamplerState(sampler.gpuResourceID, index: index)
            case nil: table.setSamplerState(MTLResourceID(), index: index)
            }
        }
        return table
    }

    public mutating func reset() { generation &+= 1 }
}
