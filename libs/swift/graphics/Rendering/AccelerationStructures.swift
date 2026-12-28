@unsafe @preconcurrency public import Metal

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [GRAPH]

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
        let scratch = try buffer(of: UInt8.self, count: max(bytes, 1), label: label)
        let uses =
            resources.map { PassResourceUsage(resource: $0, access: .read(stages: .accelerationStructure)) } + [
                PassResourceUsage(resource: structure, access: access), PassResourceUsage(resource: scratch, access: .write(stages: .accelerationStructure))
            ]
        try computePass(label: label, usages: uses) { scope in command(scope.encoder, scratch.wholeRange) }
    }
}

// --- [RENDERER]

extension Renderer {
    public func buildAccelerationStructure(
        _ descriptor: sending MTL4AccelerationStructureDescriptor, reading resources: [any MTLResource], after producers: [GPUSubmission] = [], waitingFor: [QueueEventWait] = []
    ) async throws(RenderingError) -> any MTLAccelerationStructure {
        var built: (any MTLAccelerationStructure)?
        let submission = try await offscreen.submit(label: "Acceleration structure build", after: producers, waitingFor: waitingFor) { graph throws(RenderingError) in
            built = try graph.build(descriptor, reading: resources)
        }
        _ = try await submission.completion()
        return switch built {
        case let structure?: structure
        case nil: throw .unavailable(.accelerationStructure)
        }
    }

    public func compacted(_ structure: any MTLAccelerationStructure, waitingFor: [QueueEventWait] = []) async throws(RenderingError) -> any MTLAccelerationStructure {
        let measured = try device.buffer(of: UInt64.self, count: 1, options: .storageModeShared, label: "Acceleration structure size")
        try await run("Acceleration structure size", reading: structure, writing: measured, waitingFor: waitingFor) { encoder in
            encoder.writeCompactedSize(sourceAccelerationStructure: structure, destinationBuffer: measured.wholeRange)
        }
        let compact = try device.accelerationStructure(bytes: Int(clamping: unsafe measured.contents().load(as: UInt64.self)))
        compact.label = structure.label
        try await run("Acceleration structure compaction", reading: structure, writing: compact) { encoder in
            encoder.copyAndCompact(sourceAccelerationStructure: structure, destinationAccelerationStructure: compact)
        }
        return compact
    }

    private func run(
        _ label: String, reading source: any MTLAllocation, writing target: any MTLAllocation, waitingFor: [QueueEventWait] = [], _ command: (any MTL4ComputeCommandEncoder) -> Void
    ) async throws(RenderingError) {
        let usages = [PassResourceUsage(resource: source, access: .read(stages: .accelerationStructure)), PassResourceUsage(resource: target, access: .write(stages: .accelerationStructure))]
        _ = try await offscreen.submit(label: label, waitingFor: waitingFor) { graph throws(RenderingError) in try graph.computePass(label: label, usages: usages) { scope in command(scope.encoder) } }
            .completion()
    }
}

// --- [DEVICE]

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

extension MTLBuffer { fileprivate var wholeRange: MTL4BufferRange { MTL4BufferRange(bufferAddress: gpuAddress, length: UInt64(length)) } }
