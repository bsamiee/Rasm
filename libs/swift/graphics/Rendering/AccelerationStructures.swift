@unsafe @preconcurrency public import Metal

// --- [GRAPH] ---------------------------------------------------------------------------

extension PassGraph {
    public mutating func build(
        _ descriptor: MTL4AccelerationStructureDescriptor, reading resources: [any MTLResource], label: String = "Acceleration structure build"
    ) throws(RenderingError) -> any MTLAccelerationStructure {
        let device = commandQueue.device
        let sizes = try device.sizes(of: descriptor)
        let structure = try device.accelerationStructure(bytes: sizes.accelerationStructureSize)
        try encode(label: label, reading: resources, into: structure, access: .write(stages: .accelerationStructure), scratch: sizes.buildScratchBufferSize) { encoder, scratch in
            encoder.build(destinationAccelerationStructure: structure, descriptor: descriptor, scratchBuffer: scratch)
        }
        return structure
    }

    public mutating func refit(
        _ structure: any MTLAccelerationStructure, to descriptor: MTL4AccelerationStructureDescriptor, reading resources: [any MTLResource], options: MTLAccelerationStructureRefitOptions = [],
        label: String = "Acceleration structure refit"
    ) throws(RenderingError) {
        let sizes = try commandQueue.device.sizes(of: descriptor)
        try RenderingError.require(descriptor.usage.contains(.refit) && sizes.accelerationStructureSize <= structure.size, .parameters)
        try encode(label: label, reading: resources, into: structure, access: .readWrite(stages: .accelerationStructure), scratch: sizes.refitScratchBufferSize) { encoder, scratch in
            encoder.refit(sourceAccelerationStructure: structure, descriptor: descriptor, destinationAccelerationStructure: nil, scratchBuffer: scratch, options: options)
        }
    }

    private mutating func encode(
        label: String, reading resources: [any MTLResource], into structure: any MTLAccelerationStructure, access: ResourceAccess, scratch bytes: Int,
        _ command: (any MTL4ComputeCommandEncoder, MTL4BufferRange) -> Void
    ) throws(RenderingError) {
        let device = commandQueue.device
        try RenderingError.require(structure.device === device && resources.allSatisfy { $0.device === device }, .sameDevice)
        let scratch = try buffer(of: UInt8.self, count: max(bytes, 1), label: label)
        let uses =
            resources.map { PassResourceUsage(resource: $0, access: .read(stages: .accelerationStructure)) } + [
                PassResourceUsage(resource: structure, access: access), PassResourceUsage(resource: scratch, access: .write(stages: .accelerationStructure))
            ]
        try computePass(label: label, usages: uses) { scope in command(scope.encoder, MTL4BufferRange(bufferAddress: scratch.gpuAddress, length: UInt64(scratch.length))) }
    }
}

// --- [RENDERER] ------------------------------------------------------------------------

extension Renderer {
    public func buildAccelerationStructure(
        _ descriptor: sending MTL4AccelerationStructureDescriptor, reading resources: [any MTLResource], after producers: [GPUSubmission] = [], waitingFor: [QueueEventWait] = []
    ) async throws(RenderingError) -> any MTLAccelerationStructure {
        var built: (any MTLAccelerationStructure)?
        let ticket = try await offscreen.submit(label: "Acceleration structure build", after: producers, waitingFor: waitingFor) { graph throws(RenderingError) in
            built = try graph.build(descriptor, reading: resources)
        }
        _ = try await ticket.completion()
        return switch built {
        case let structure?: structure
        case nil: throw .unavailable(.accelerationStructure)
        }
    }

    public func compacted(_ structure: any MTLAccelerationStructure, waitingFor: [QueueEventWait] = []) async throws(RenderingError) -> any MTLAccelerationStructure {
        try RenderingError.require(structure.device === device, .sameDevice)
        let ring = offscreen
        let measured = try device.buffer(of: UInt64.self, count: 1, options: .storageModeShared, label: "Acceleration structure size")
        let measuring = try await ring.submit(label: "Acceleration structure size", waitingFor: waitingFor) { graph throws(RenderingError) in
            try graph.computePass(
                label: "Acceleration structure size",
                usages: [PassResourceUsage(resource: structure, access: .read(stages: .accelerationStructure)), PassResourceUsage(resource: measured, access: .write(stages: .accelerationStructure))]
            ) { scope in
                scope.encoder.writeCompactedSize(sourceAccelerationStructure: structure, destinationBuffer: MTL4BufferRange(bufferAddress: measured.gpuAddress, length: UInt64(measured.length)))
            }
        }
        _ = try await measuring.completion()
        let compact = try device.accelerationStructure(bytes: Int(clamping: unsafe measured.contents().load(as: UInt64.self)))
        compact.label = structure.label
        let copying = try await ring.submit(label: "Acceleration structure compaction") { graph throws(RenderingError) in
            try graph.computePass(
                label: "Acceleration structure compaction",
                usages: [PassResourceUsage(resource: structure, access: .read(stages: .accelerationStructure)), PassResourceUsage(resource: compact, access: .write(stages: .accelerationStructure))]
            ) { scope in scope.encoder.copyAndCompact(sourceAccelerationStructure: structure, destinationAccelerationStructure: compact) }
        }
        _ = try await copying.completion()
        return compact
    }
}

// --- [DEVICE] --------------------------------------------------------------------------

extension MTLDevice {
    fileprivate func sizes(of descriptor: MTL4AccelerationStructureDescriptor) throws(RenderingError) -> MTLAccelerationStructureSizes {
        try RenderingError.require(supportsRaytracing, .rayTracing)
        let sizes = accelerationStructureSizes(descriptor: descriptor)
        try RenderingError.require(sizes.accelerationStructureSize > 0, .parameters)
        return sizes
    }

    fileprivate func accelerationStructure(bytes: Int) throws(RenderingError) -> any MTLAccelerationStructure {
        try RenderingError.require(bytes > 0, .parameters)
        return switch makeAccelerationStructure(size: bytes) {
        case let structure?: structure
        case nil: throw .unavailable(.accelerationStructure)
        }
    }
}
