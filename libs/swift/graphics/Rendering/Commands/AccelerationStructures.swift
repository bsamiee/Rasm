internal import Algorithms
internal import Encoding
@unsafe @preconcurrency public import Metal

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [GRAPH]

extension PassGraph {
    public mutating func build(
        _ descriptor: MTL4AccelerationStructureDescriptor, reading resources: [any MTLAllocation], label: String = "Acceleration structure build"
    ) throws(RenderingError) -> any MTLAccelerationStructure {
        let device = commandQueue.device
        let sizes = try device.sizes(of: descriptor)
        let structure = try device.accelerationStructure(bytes: sizes.accelerationStructureSize)
        try encode(label: label, reading: resources, into: structure, access: .write(stages: .accelerationStructure), scratch: sizes.buildScratchBufferSize) { encoder, scratch in
            encoder.build(destinationAccelerationStructure: structure, descriptor: descriptor, scratchBuffer: scratch)
        }
        return structure
    }

    public mutating func build(
        _ descriptors: [MTL4AccelerationStructureDescriptor], reading resources: [any MTLAllocation] = [], scratchBudget: Int = 1 << 26, label: String = "Acceleration structure builds"
    ) throws(RenderingError) -> (structures: [any MTLAccelerationStructure], heap: any MTLHeap) {
        try RenderingError.require(!descriptors.isEmpty, .requiredInput)
        let device = commandQueue.device
        let sizes = try descriptors.map { descriptor throws(RenderingError) in try device.sizes(of: descriptor) }
        let rooms = sizes.map { size in device.heapAccelerationStructureSizeAndAlign(size: size.accelerationStructureSize) }
        let places = rooms.reductions(0) { end, room in RecordArena.aligned(end, alignment: room.align) + room.size }
        let heap = try device.heap(bytes: places[rooms.count], label: label)
        let structures = try zip(sizes, zip(rooms, places.dropFirst())).map { size, place throws(RenderingError) -> any MTLAccelerationStructure in
            try RenderingError.require(heap.makeAccelerationStructure(size: size.accelerationStructureSize, offset: place.1 - place.0.size), or: .unavailable(.accelerationStructure))
        }
        let starts = sizes.reductions(0) { start, size in start + RecordArena.aligned(max(size.buildScratchBufferSize, 1), alignment: 256) }
        let ends = zip(starts, sizes).map { start, size in start + size.buildScratchBufferSize }
        let limit = min(scratchBudget, device.maxBufferLength)
        let largest = sizes.map(\.buildScratchBufferSize).max() ?? 0
        try RenderingError.require(largest <= limit, .capacity(largest, limit: limit))
        let batch = descriptors.indices.reductions(0) { first, index in ends[index] - starts[first] > limit ? index : first }
        let groups = descriptors.indices.chunked(on: { index in batch[index + 1] }).map { _, group in group }
        let widest = groups.map { group in ends[group.upperBound - 1] - starts[group.lowerBound] }.max() ?? 0
        let scratch = try buffer(of: UInt8.self, count: max(widest, 1), label: label)
        let uses =
            resources.map { resource in PassResourceUsage(resource: resource, access: .read(stages: .accelerationStructure)) }
            + [heap as any MTLAllocation, scratch].map { written in PassResourceUsage(resource: written, access: .write(stages: .accelerationStructure)) }
        try groups.encodeEach { group throws(RenderingError) in
            try computePass(label: label, usages: uses) { scope in
                group.forEach { index in
                    let room = MTL4BufferRange(bufferAddress: scratch.gpuAddress + UInt64(starts[index] - starts[group.lowerBound]), length: UInt64(ends[index] - starts[index]))
                    scope.encoder.build(destinationAccelerationStructure: structures[index], descriptor: descriptors[index], scratchBuffer: room)
                }
            }
        }
        return (structures, heap)
    }

    public mutating func refit(
        _ structure: any MTLAccelerationStructure, to descriptor: MTL4AccelerationStructureDescriptor, reading resources: [any MTLAllocation],
        options: MTLAccelerationStructureRefitOptions = .vertexData, label: String = "Acceleration structure refit"
    ) throws(RenderingError) {
        let sizes = try commandQueue.device.sizes(of: descriptor)
        try RenderingError.require(descriptor.usage.contains(.refit) && sizes.accelerationStructureSize <= structure.size, .parameters)
        try encode(label: label, reading: resources, into: structure, access: .readWrite(stages: .accelerationStructure), scratch: sizes.refitScratchBufferSize) { encoder, scratch in
            encoder.refit(sourceAccelerationStructure: structure, descriptor: descriptor, destinationAccelerationStructure: nil, scratchBuffer: scratch, options: options)
        }
    }

    private mutating func encode(
        label: String, reading resources: [any MTLAllocation], into structure: any MTLAccelerationStructure, access: ResourceAccess, scratch bytes: Int,
        _ command: (any MTL4ComputeCommandEncoder, MTL4BufferRange) -> Void
    ) throws(RenderingError) {
        let scratch = try bytes == 0 ? nil : buffer(of: UInt8.self, count: bytes, label: label)
        let uses =
            resources.map { resource in PassResourceUsage(resource: resource, access: .read(stages: .accelerationStructure)) } + [PassResourceUsage(resource: structure, access: access)]
            + [scratch].compactMap(\.self).map { scratch in PassResourceUsage(resource: scratch, access: .write(stages: .accelerationStructure)) }
        try computePass(label: label, usages: uses) { scope in command(scope.encoder, scratch?.wholeRange ?? MTL4BufferRange(bufferAddress: 0, length: 0)) }
    }
}

// --- [RENDERER]

extension Renderer {
    public func buildAccelerationStructure(
        _ descriptor: sending MTL4AccelerationStructureDescriptor, reading resources: [any MTLAllocation], after producers: [GPUSubmission] = [], waitingFor: [QueueEventWait] = []
    ) async throws(RenderingError) -> any MTLAccelerationStructure {
        var built: (any MTLAccelerationStructure)?
        let submission = try await offscreenRing().submit(label: "Acceleration structure build", after: producers, waitingFor: waitingFor) { graph throws(RenderingError) in
            built = try graph.build(descriptor, reading: resources)
        }
        _ = try await submission.completion()
        return try RenderingError.require(built, or: .unavailable(.accelerationStructure))
    }

    public func compacted(_ structure: any MTLAccelerationStructure, waitingFor: [QueueEventWait] = []) async throws(RenderingError) -> any MTLAccelerationStructure {
        let ring = try offscreenRing()
        let measured = try device.buffer(of: UInt64.self, count: 1, options: .storageModeShared, label: "Acceleration structure size")
        try await run("Acceleration structure size", reading: structure, writing: measured, on: ring, waitingFor: waitingFor) { encoder in
            encoder.writeCompactedSize(sourceAccelerationStructure: structure, destinationBuffer: measured.wholeRange)
        }
        let compact = try device.accelerationStructure(bytes: Int(clamping: unsafe measured.contents().load(as: UInt64.self)))
        compact.label = structure.label
        try await run("Acceleration structure compaction", reading: structure, writing: compact, on: ring) { encoder in
            encoder.copyAndCompact(sourceAccelerationStructure: structure, destinationAccelerationStructure: compact)
        }
        return compact
    }

    private func run(
        _ label: String, reading source: any MTLAllocation, writing target: any MTLAllocation, on ring: FrameRing, waitingFor: [QueueEventWait] = [], _ command: (any MTL4ComputeCommandEncoder) -> Void
    ) async throws(RenderingError) {
        let usages = [PassResourceUsage(resource: source, access: .read(stages: .accelerationStructure)), PassResourceUsage(resource: target, access: .write(stages: .accelerationStructure))]
        _ = try await ring.submit(label: label, waitingFor: waitingFor) { graph throws(RenderingError) in try graph.computePass(label: label, usages: usages) { scope in command(scope.encoder) } }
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
        return try RenderingError.require(makeAccelerationStructure(size: bytes), or: .unavailable(.accelerationStructure))
    }
}

extension MTLBuffer { fileprivate var wholeRange: MTL4BufferRange { MTL4BufferRange(bufferAddress: gpuAddress, length: UInt64(length)) } }
