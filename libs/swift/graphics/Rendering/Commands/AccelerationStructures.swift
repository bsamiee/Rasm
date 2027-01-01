internal import Algorithms
internal import Encoding
@unsafe @preconcurrency public import Metal

// --- [OPERATIONS] ----------------------------------------------------------------------

extension PassGraph {
    public mutating func build(
        _ descriptor: MTL4AccelerationStructureDescriptor, reading resources: [any MTLAllocation], label: String = "Acceleration structure build"
    ) throws(RenderingError) -> any MTLAccelerationStructure {
        let device = commandQueue.device
        let sizes = try device.sizes(of: descriptor)
        let structure = try device.accelerationStructure(bytes: sizes.accelerationStructureSize)
        try encode(label: label, reading: resources, into: structure, scratch: sizes.buildScratchBufferSize) { encoder, scratch in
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
        let limit = min(scratchBudget, device.maxBufferLength)
        let largest = sizes.lazy.map(\.buildScratchBufferSize).max() ?? 0
        try RenderingError.require(largest <= limit, .capacity(largest, limit: limit))
        let rooms = sizes.map { size in device.heapAccelerationStructureSizeAndAlign(size: size.accelerationStructureSize) }
        let places = rooms.reductions(Int?.some(0)) { previous, room in
            previous.flatMap { end in room.align > 0 && room.size > 0 && end <= Int.max - room.size - (room.align - 1) ? RecordArena.aligned(end, alignment: room.align) + room.size : nil }
        }
        let heap = try device.heap(bytes: RenderingError.require(places[rooms.count], or: .unavailable(.accelerationStructure)), label: label)
        let structures = try sizes.indices.map { index throws(RenderingError) -> any MTLAccelerationStructure in
            let end = try RenderingError.require(places[index + 1], or: .unavailable(.accelerationStructure))
            return try RenderingError.require(heap.makeAccelerationStructure(size: sizes[index].accelerationStructureSize, offset: end - rooms[index].size), or: .unavailable(.accelerationStructure))
        }
        let spans: [(first: Int, bytes: Range<Int>)] = sizes.indices.reductions((first: 0, bytes: 0..<0)) { previous, index in
            let (end, length) = (previous.bytes.upperBound, sizes[index].buildScratchBufferSize)
            let padding = -end & (256 - 1)
            let fits = padding <= limit - length - end
            let start = fits ? end + padding : 0
            return (fits ? previous.first : index, start..<(start + length))
        }
        let widest = spans.lazy.map { span in span.bytes.upperBound }.max() ?? 0
        let scratch = try widest == 0 ? nil : buffer(of: UInt8.self, count: widest, label: label)
        let reads = resources.map { resource in PassResourceUsage(resource: resource, access: .read(stages: .accelerationStructure)) }
        let write = ResourceAccess.write(stages: .accelerationStructure)
        try sizes.indices.chunked(on: { index in spans[index + 1].first }).forEach { _, group throws(RenderingError) in
            let writes = group.map { index in PassResourceUsage(resource: structures[index], access: write) }
            let intervals = scratch.map { buffer in group.map { index in PassResourceUsage(buffer: buffer, bytes: spans[index + 1].bytes, access: write) } } ?? []
            try computePass(label: label, usages: reads + writes + intervals) { scope in
                group.forEach { index in
                    let bytes = spans[index + 1].bytes
                    let room = MTL4BufferRange(bufferAddress: bytes.isEmpty ? 0 : (scratch?.gpuAddress ?? 0) + UInt64(bytes.lowerBound), length: UInt64(bytes.count))
                    scope.encoder.build(destinationAccelerationStructure: structures[index], descriptor: descriptors[index], scratchBuffer: room)
                }
            }
        }
        return (structures, heap)
    }

    public mutating func refit(
        _ structure: any MTLAccelerationStructure, to descriptor: MTL4AccelerationStructureDescriptor, into destination: (any MTLAccelerationStructure)? = nil, reading resources: [any MTLAllocation],
        options: MTLAccelerationStructureRefitOptions = .vertexData, label: String = "Acceleration structure refit"
    ) throws(RenderingError) {
        let target = destination ?? structure
        try RenderingError.require(structure.device === commandQueue.device && target.device === structure.device, .sameDevice)
        try RenderingError.require(descriptor.usage.contains(.refit), .parameters)
        try RenderingError.require(target.size >= structure.size, .capacity(structure.size, limit: target.size))
        let sizes = try commandQueue.device.sizes(of: descriptor)
        try encode(label: label, reading: resources, from: structure, into: target, scratch: sizes.refitScratchBufferSize) { encoder, scratch in
            encoder.refit(sourceAccelerationStructure: structure, descriptor: descriptor, destinationAccelerationStructure: destination, scratchBuffer: scratch, options: options)
        }
    }

    private mutating func encode(
        label: String, reading resources: [any MTLAllocation], from source: (any MTLAccelerationStructure)? = nil, into target: any MTLAccelerationStructure, scratch bytes: Int,
        _ command: (any MTL4ComputeCommandEncoder, MTL4BufferRange) -> Void
    ) throws(RenderingError) {
        let inPlace = source === target
        let inputs = resources + (inPlace ? [] : [source].compactMap(\.self))
        try RenderingError.require(!StorageIdentity.overlaps(inputs, [target]), .disjointStorage)
        let reads = inputs.map { resource in PassResourceUsage(resource: resource, access: .read(stages: .accelerationStructure)) }
        let output = PassResourceUsage(resource: target, access: inPlace ? .readWrite(stages: .accelerationStructure) : .write(stages: .accelerationStructure))
        let scratch = try bytes == 0 ? nil : buffer(of: UInt8.self, count: bytes, label: label)
        let workspace = [scratch].compactMap(\.self).map { scratch in PassResourceUsage(buffer: scratch, bytes: 0..<bytes, access: .write(stages: .accelerationStructure)) }
        let range = MTL4BufferRange(bufferAddress: scratch?.gpuAddress ?? 0, length: UInt64(bytes))
        try computePass(label: label, usages: reads + [output] + workspace) { scope in command(scope.encoder, range) }
    }
}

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

    public func compacted(
        _ structure: any MTLAccelerationStructure, reading resources: [any MTLAllocation] = [], waitingFor: [QueueEventWait] = []
    ) async throws(RenderingError) -> any MTLAccelerationStructure {
        try RenderingError.require(structure.device === device, .sameDevice)
        let ring = try offscreenRing()
        let measured = try device.buffer(of: UInt64.self, count: 1, options: .storageModeShared, label: "Acceleration structure size")
        try await run(.compactedSize(structure, to: measured, offset: 0, reading: resources), on: ring, waitingFor: waitingFor)
        let bytes = try unsafe measured.withRows(of: UInt64.self, count: 1) { rows throws(RenderingError) in try RenderingError.require(Int(exactly: rows[0]), or: .unmet(.parameters)) }
        let compact = try device.accelerationStructure(bytes: bytes)
        compact.label = structure.label
        try await run(.structure(structure, to: compact, compactedSize: bytes, reading: resources), on: ring)
        return compact
    }

    private func run(_ transfer: Transfer, on ring: FrameRing, waitingFor: [QueueEventWait] = []) async throws(RenderingError) {
        _ = try await ring.submit(label: transfer.label, waitingFor: waitingFor) { graph throws(RenderingError) in try graph.computePass(label: transfer.label) { scope in scope.perform(transfer) } }
            .completion()
    }
}

extension MTLDevice {
    fileprivate func sizes(of descriptor: MTL4AccelerationStructureDescriptor) throws(RenderingError) -> MTLAccelerationStructureSizes {
        try RenderingError.require(supportsRaytracing, .rayTracing)
        let sizes = accelerationStructureSizes(descriptor: descriptor)
        try RenderingError.require(sizes.accelerationStructureSize > 0 && sizes.buildScratchBufferSize >= 0 && sizes.refitScratchBufferSize >= 0, .parameters)
        return sizes
    }

    fileprivate func accelerationStructure(bytes: Int) throws(RenderingError) -> any MTLAccelerationStructure {
        try RenderingError.require(bytes > 0, .parameters)
        return try RenderingError.require(makeAccelerationStructure(size: bytes), or: .unavailable(.accelerationStructure))
    }
}
