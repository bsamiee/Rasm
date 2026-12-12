internal import Algorithms
public import Encoding
internal import IOSurface
@unsafe @preconcurrency public import Metal

// --- [MODELS] --------------------------------------------------------------------------

internal func storage(of resource: any MTLAllocation) -> any MTLAllocation {
    switch resource as? any MTLTexture {
    case let texture?:
        switch texture.parent {
        case let parent?: storage(of: parent)
        case nil: texture.buffer ?? resource
        }
    case nil: (resource as? any MTLTensor)?.buffer ?? resource
    }
}

package enum StorageIdentity: Hashable {
    case allocation(ObjectIdentifier)
    case surface(id: IOSurfaceID, plane: Int)
    case placement(ObjectIdentifier)
    case metalFX(ObjectIdentifier)

    enum Region: Hashable {
        case allocation(ObjectIdentifier)
        case placed(ObjectIdentifier, Range<Int>)
        case heap(Range<Int>)

        var bytes: Range<Int>? {
            switch self {
            case .allocation: nil
            case .placed(_, let bytes), .heap(let bytes): bytes
            }
        }

        func overlaps(_ other: Self) -> Bool {
            switch (bytes, other.bytes) {
            case let (left?, right?): left.overlaps(right)
            case (nil, nil): true
            default: false
            }
        }

        func sharesAllocation(with other: Self) -> Bool {
            switch (self, other) {
            case let (.allocation(left), .allocation(right)), let (.placed(left, _), .placed(right, _)): left == right
            default: false
            }
        }

        func subtracting(_ written: RangeSet<Int>) -> [Self] {
            switch self {
            case .allocation: [self]
            case .placed(let origin, let bytes): RangeSet(bytes).subtracting(written).ranges.map { .placed(origin, $0) }
            case .heap(let bytes): RangeSet(bytes).subtracting(written).ranges.map(Self.heap)
            }
        }
    }

    static func region(of allocation: any MTLAllocation) -> (Self, Region) {
        let root = storage(of: allocation)
        let origin = ObjectIdentifier(root)
        let resource = root as? any MTLResource
        switch (root as? any MTLHeap, resource, resource?.heap) {
        case (let heap?, _, _) where heap.type == .placement: return (.placement(origin), .heap(0..<heap.size))
        case (_, let resource?, let heap?) where resource.storageMode != .memoryless && heap.type == .placement:
            let start = resource.heapOffset
            return (.placement(ObjectIdentifier(heap)), .placed(origin, start..<(start + resource.allocatedSize)))
        default:
            let surface = (root as? any MTLTexture).flatMap { texture in texture.iosurface.map { Self.surface(id: IOSurfaceGetID($0), plane: texture.iosurfacePlane) } }
            return (surface ?? .allocation(origin), .allocation(origin))
        }
    }

    package static func overlaps(_ first: any MTLAllocation, _ second: any MTLAllocation) -> Bool {
        let (left, leftRegion) = region(of: first)
        let (right, rightRegion) = region(of: second)
        return left == right && leftRegion.overlaps(rightRegion)
    }
}

public enum ResourceAccess: Sendable {
    case read(stages: MTLStages)
    case write(stages: MTLStages)
    case readWrite(stages: MTLStages)

    var readStages: MTLStages {
        switch self {
        case .read(let stages), .readWrite(let stages): stages
        case .write: []
        }
    }

    var writeStages: MTLStages {
        switch self {
        case .write(let stages), .readWrite(let stages): stages
        case .read: []
        }
    }
}

public struct PassResourceUsage: Sendable {
    public let resource: any MTLAllocation
    public let access: ResourceAccess

    public init(resource: any MTLAllocation, access: ResourceAccess) {
        self.resource = resource
        self.access = access
    }
}

public struct QueueEventWait: Sendable {
    public let event: any MTLSharedEvent
    public let value: UInt64

    public init(event: any MTLSharedEvent, value: UInt64) {
        self.event = event
        self.value = value
    }
}

public struct QueueEventSignal: Sendable {
    public let event: any MTLSharedEvent
    public let value: UInt64

    public init(event: any MTLSharedEvent, value: UInt64) {
        self.event = event
        self.value = value
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

public struct FencePool: ~Copyable, Sendable {
    private let device: any MTLDevice
    private var pooled: [any MTLFence] = []
    private var nextIndex = 0

    public init(device: any MTLDevice) { self.device = device }

    public mutating func reset() { nextIndex = 0 }

    public mutating func acquire() throws(DomainError<MetalPipelineReason>) -> any MTLFence {
        if nextIndex == pooled.count {
            guard let fence = device.makeFence() else { throw .init(subject: "FencePool", reason: .resourceCreationFailed("MTLFence")) }
            pooled.append(fence)
        }
        let fence = pooled[nextIndex]
        nextIndex += 1
        return fence
    }
}

struct BarrierTracker {
    enum Source {
        case encoder
        case metalFX(any MTLFence)
    }

    struct Access {
        let reads: MTLStages
        let writes: MTLStages

        var stages: MTLStages { reads.union(writes) }

        func union(_ access: Self) -> Self { Self(reads: reads.union(access.reads), writes: writes.union(access.writes)) }
    }

    struct Accesses {
        let storage: [StorageIdentity: [StorageIdentity.Region: Access]]

        init(_ usages: [PassResourceUsage], effect: ObjectIdentifier? = nil) {
            let effects = effect.map { [StorageIdentity.metalFX($0): [StorageIdentity.Region.allocation($0): Access(reads: .dispatch, writes: .dispatch)]] } ?? [:]
            storage = usages.reduce(into: effects) { storage, usage in
                let access = Access(reads: usage.access.readStages, writes: usage.access.writeStages)
                let planes = (usage.resource as? any MTLTensor)?.auxiliaryPlanes ?? []
                let primary = CollectionOfOne(StorageIdentity.region(of: usage.resource))
                let auxiliary = planes.lazy.compactMap(\.buffer).map { StorageIdentity.region(of: $0) }
                chain(primary, auxiliary).forEach { backing, region in storage[backing, default: [:]][region] = storage[backing]?[region].map { $0.union(access) } ?? access }
            }
        }
    }

    struct Dependencies {
        enum Boundary {
            case encoder
            case queue
        }

        struct Barrier: Hashable {
            let before: MTLStages
            let visibility: MTL4VisibilityOptions

            func hash(into hasher: inout Hasher) {
                hasher.combine(before.rawValue)
                hasher.combine(visibility.rawValue)
            }
        }

        struct FenceWait {
            let fence: any MTLFence
            var stages: MTLStages = []
            var aliasStages: MTLStages = []
        }

        private(set) var barriers: [Barrier: MTLStages] = [:]
        private(set) var fences: [ObjectIdentifier: FenceWait] = [:]

        mutating func include(_ source: Source, after: MTLStages, before: MTLStages, visibility: MTL4VisibilityOptions) {
            switch (source, before.isEmpty, after.isEmpty) {
            case (.encoder, false, false): barriers[Barrier(before: before, visibility: visibility), default: []].formUnion(after)
            case (.metalFX(let fence), false, _):
                let keyPath: WritableKeyPath<FenceWait, MTLStages> = visibility.contains(.resourceAlias) ? \.aliasStages : \.stages
                fences[ObjectIdentifier(fence), default: FenceWait(fence: fence)][keyPath: keyPath].formUnion(before)
            default: ()
            }
        }

        func encodeBarriers(in encoder: any MTL4CommandEncoder, at boundary: Boundary) {
            barriers.forEach { barrier, after in
                let aliases = barriers[Barrier(before: barrier.before, visibility: .resourceAlias)] ?? []
                let device = barriers[Barrier(before: barrier.before, visibility: .device)] ?? []
                let uncovered =
                    switch barrier.visibility {
                    case .resourceAlias: after
                    case .device: after.subtracting(aliases)
                    default: after.subtracting(device.union(aliases))
                    }
                switch (boundary, uncovered.isEmpty) {
                case (_, true): ()
                case (.encoder, false): encoder.barrier(afterEncoderStages: uncovered, beforeEncoderStages: barrier.before, visibilityOptions: barrier.visibility)
                case (.queue, false): encoder.barrier(afterQueueStages: uncovered, beforeStages: barrier.before, visibilityOptions: barrier.visibility)
                }
            }
        }
    }

    private struct History {
        var write: (source: Source, stages: MTLStages, ticket: UInt64)?
        var encoderReads: [UInt64: MTLStages] = [:]
        var metalFXReads: [ObjectIdentifier: (fence: any MTLFence, ticket: UInt64)] = [:]

        func pending(after completed: UInt64) -> Self? {
            let pending = Self(
                write: write.flatMap { $0.ticket > completed ? $0 : nil }, encoderReads: encoderReads.filter { ticket, _ in ticket > completed },
                metalFXReads: metalFXReads.filter { _, access in access.ticket > completed })
            return pending.write == nil && pending.encoderReads.isEmpty && pending.metalFXReads.isEmpty ? nil : pending
        }

        func union(_ other: Self) -> Self {
            Self(
                write: write ?? other.write, encoderReads: encoderReads.merging(other.encoderReads) { first, second in first.union(second) },
                metalFXReads: metalFXReads.merging(other.metalFXReads) { first, second in first.ticket > second.ticket ? first : second })
        }

        mutating func record(_ access: Access, from source: Source, ticket: UInt64) {
            write = access.writes.isEmpty ? write : (source, access.writes, ticket)
            let reads = access.reads.subtracting(access.writes)
            switch (source, reads.isEmpty) {
            case (.encoder, false): encoderReads[ticket, default: []].formUnion(reads)
            case (.metalFX(let fence), false): metalFXReads[ObjectIdentifier(fence)] = (fence, ticket)
            default: ()
            }
        }
    }

    private var history: [StorageIdentity: [StorageIdentity.Region: History]] = [:]
    private var ticket: UInt64 = 0
    private var completedThrough: UInt64 = 0

    mutating func beginSubmission(completedThrough completed: UInt64) {
        ticket += 1
        switch completed > completedThrough {
        case true:
            completedThrough = completed
            history = history.compactMapValues { regions in
                let pending = regions.compactMapValues { $0.pending(after: completed) }
                return pending.isEmpty ? nil : pending
            }
        case false: ()
        }
    }

    mutating func discardHistory() { history.removeAll(keepingCapacity: true) }

    func dependencies(for accesses: Accesses) -> Dependencies {
        accesses.storage.reduce(into: Dependencies()) { dependencies, storage in
            history[storage.key]?.forEach { prior, previous in
                storage.value.forEach { region, access in
                    switch prior.overlaps(region) {
                    case true:
                        let aliases = !prior.sharesAllocation(with: region)
                        previous.write.map { write in dependencies.include(write.source, after: write.stages, before: access.stages, visibility: aliases ? .resourceAlias : .device) }
                        switch access.writes.isEmpty {
                        case true: ()
                        case false:
                            let visibility: MTL4VisibilityOptions = aliases ? .resourceAlias : []
                            let readers = previous.encoderReads.values.reduce(MTLStages()) { stages, reader in stages.union(reader) }
                            dependencies.include(.encoder, after: readers, before: access.writes, visibility: visibility)
                            previous.metalFXReads.values.forEach { dependencies.include(.metalFX($0.fence), after: [], before: access.writes, visibility: visibility) }
                        }
                    case false: ()
                    }
                }
            }
        }
    }

    mutating func record(_ accesses: Accesses, source: Source) {
        accesses.storage.forEach { backing, regions in
            let previous = history[backing] ?? [:]
            let remaining: [StorageIdentity.Region: History]
            switch backing {
            case .placement:
                let written = RangeSet(regions.lazy.filter { !$0.value.writes.isEmpty }.map(\.key).compactMap(\.bytes))
                remaining =
                    written.isEmpty
                    ? previous : Dictionary(previous.flatMap { region, access in region.subtracting(written).map { ($0, access) } }, uniquingKeysWith: { first, second in first.union(second) })
            default: remaining = regions.values.contains { !$0.writes.isEmpty } ? [:] : previous
            }
            let next = regions.reduce(into: remaining) { histories, usage in histories[usage.key, default: History()].record(usage.value, from: source, ticket: ticket) }
            history[backing] = next
        }
    }
}

private protocol RecordingScope: ~Copyable { mutating func takeResidency() -> RecordingResidency }

public struct RenderPassScope: ~Copyable, ~Sendable, RecordingScope {
    // --- [STATE]

    public let encoder: any MTL4RenderCommandEncoder
    private var residency: RecordingResidency
    private var boundPipeline: ObjectIdentifier?
    private var boundDepthStencil: ObjectIdentifier?
    private var boundCullMode: MTLCullMode?
    private var boundWinding: MTLWinding?
    private var boundTriangleFillMode: MTLTriangleFillMode?
    private var boundDepthBias: (bias: Float, slope: Float, clamp: Float)?
    private var boundStencilReference: (front: UInt32, back: UInt32)?

    init(encoder: any MTL4RenderCommandEncoder, residency: consuming RecordingResidency) {
        self.encoder = encoder
        self.residency = residency
    }

    fileprivate mutating func takeResidency() -> RecordingResidency { exchange(&residency, with: RecordingResidency()) }

    // --- [CONFIGURATION]

    public mutating func setRenderPipelineState(_ pipelineState: any MTLRenderPipelineState) {
        let identifier = ObjectIdentifier(pipelineState)
        guard boundPipeline != identifier else { return }
        boundPipeline = identifier
        residency.retain(renderPipeline: pipelineState)
        encoder.setRenderPipelineState(pipelineState)
    }

    public mutating func setDepthStencilState(_ state: (any MTLDepthStencilState)?) {
        let identifier = state.map { depthState in ObjectIdentifier(depthState) }
        guard boundDepthStencil != identifier else { return }
        boundDepthStencil = identifier
        if let state { residency.retain(depthStencilState: state) }
        encoder.setDepthStencilState(state)
    }

    public mutating func setCullMode(_ cullMode: MTLCullMode) {
        guard boundCullMode != cullMode else { return }
        boundCullMode = cullMode
        encoder.setCullMode(cullMode)
    }

    public mutating func setFrontFacing(_ winding: MTLWinding) {
        guard boundWinding != winding else { return }
        boundWinding = winding
        encoder.setFrontFacing(winding)
    }

    public mutating func setTriangleFillMode(_ fillMode: MTLTriangleFillMode) {
        guard boundTriangleFillMode != fillMode else { return }
        boundTriangleFillMode = fillMode
        encoder.setTriangleFillMode(fillMode)
    }

    public mutating func setDepthBias(_ bias: Float, slopeScale: Float, clamp: Float) {
        let next = (bias, slopeScale, clamp)
        if let current = boundDepthBias, current == next { return }
        boundDepthBias = next
        encoder.setDepthBias(bias, slopeScale: slopeScale, clamp: clamp)
    }

    public mutating func setStencilReferenceValue(front: UInt32, back: UInt32) {
        let next = (front, back)
        if let current = boundStencilReference, current == next { return }
        boundStencilReference = next
        encoder.setStencilReferenceValue(front: front, back: back)
    }

    public func setViewport(_ viewport: MTLViewport) { encoder.setViewport(viewport) }

    public func setScissorRect(_ rect: MTLScissorRect) { encoder.setScissorRect(rect) }

    public mutating func setArgumentTable(_ table: (any MTL4ArgumentTable)?, atStages stages: MTLRenderStages) {
        if let table { residency.retain(table: table) }
        encoder.setArgumentTable(table, stages: stages)
    }

    // --- [DRAW_AND_BARRIERS]

    public func drawPrimitives(primitiveType: MTLPrimitiveType, vertexStart: Int, vertexCount: Int, instanceCount: Int = 1, baseInstance: Int = 0) {
        encoder.drawPrimitives(primitiveType: primitiveType, vertexStart: vertexStart, vertexCount: vertexCount, instanceCount: instanceCount, baseInstance: baseInstance)
    }

    public func drawPrimitives(primitiveType: MTLPrimitiveType, indirectBuffer: MTLGPUAddress) { encoder.drawPrimitives(primitiveType: primitiveType, indirectBuffer: indirectBuffer) }

    public func drawIndexedPrimitives(
        primitiveType: MTLPrimitiveType, indexCount: Int, indexType: MTLIndexType, indexBuffer: MTLGPUAddress, indexBufferLength: Int, instanceCount: Int = 1, baseVertex: Int = 0,
        baseInstance: Int = 0
    ) {
        encoder.drawIndexedPrimitives(
            primitiveType: primitiveType, indexCount: indexCount, indexType: indexType, indexBuffer: indexBuffer, indexBufferLength: indexBufferLength, instanceCount: instanceCount,
            baseVertex: baseVertex, baseInstance: baseInstance)
    }

    public func drawIndexedPrimitives(primitiveType: MTLPrimitiveType, indexType: MTLIndexType, indexBuffer: MTLGPUAddress, indexBufferLength: Int, indirectBuffer: MTLGPUAddress) {
        encoder.drawIndexedPrimitives(primitiveType: primitiveType, indexType: indexType, indexBuffer: indexBuffer, indexBufferLength: indexBufferLength, indirectBuffer: indirectBuffer)
    }

    public mutating func executeCommands(buffer: any MTLIndirectCommandBuffer, range: Range<Int>) {
        residency.retain(buffer)
        encoder.executeCommands(buffer: buffer, range: range)
    }

    public func barrier(afterEncoderStages: MTLStages, beforeEncoderStages: MTLStages, visibilityOptions: MTL4VisibilityOptions = [.device]) throws(DomainError<MetalPipelineReason>) {
        guard !afterEncoderStages.contains(.fragment), !afterEncoderStages.contains(.tile) else {
            throw .init(subject: "RenderPassScope", reason: .invalidPassUsage("TBDR forbids .fragment or .tile in afterEncoderStages"))
        }
        encoder.barrier(afterEncoderStages: afterEncoderStages, beforeEncoderStages: beforeEncoderStages, visibilityOptions: visibilityOptions)
    }

    public func barrier(afterQueueStages: MTLStages, beforeStages: MTLStages, visibilityOptions: MTL4VisibilityOptions = [.device]) {
        encoder.barrier(afterQueueStages: afterQueueStages, beforeStages: beforeStages, visibilityOptions: visibilityOptions)
    }

    public func barrier(afterStages: MTLStages, beforeQueueStages: MTLStages, visibilityOptions: MTL4VisibilityOptions = [.device]) {
        encoder.barrier(afterStages: afterStages, beforeQueueStages: beforeQueueStages, visibilityOptions: visibilityOptions)
    }

    public mutating func updateFence(_ fence: any MTLFence, afterEncoderStages: MTLStages) {
        residency.retain(fence: fence)
        encoder.updateFence(fence, afterEncoderStages: afterEncoderStages)
    }

    public mutating func waitForFence(_ fence: any MTLFence, beforeEncoderStages: MTLStages) {
        residency.retain(fence: fence)
        encoder.waitForFence(fence, beforeEncoderStages: beforeEncoderStages)
    }

    public mutating func writeTimestamp(after stage: MTLRenderStages, counterHeap: any MTL4CounterHeap, index: Int, granularity: MTL4TimestampGranularity = .precise) {
        residency.retain(counterHeap: counterHeap)
        encoder.writeTimestamp(granularity: granularity, after: stage, counterHeap: counterHeap, index: index)
    }
}

public struct ComputePassScope: ~Copyable, ~Sendable, RecordingScope {
    // --- [STATE]

    public let encoder: any MTL4ComputeCommandEncoder
    private var residency: RecordingResidency
    private var boundPipeline: ObjectIdentifier?
    private var commands = BarrierTracker()

    init(encoder: any MTL4ComputeCommandEncoder, residency: consuming RecordingResidency) {
        self.encoder = encoder
        self.residency = residency
    }

    fileprivate mutating func takeResidency() -> RecordingResidency { exchange(&residency, with: RecordingResidency()) }

    // --- [DISPATCH_AND_BLIT]

    package mutating func encode(accessing usages: [PassResourceUsage], _ command: (inout Self) -> Void) {
        let accesses = BarrierTracker.Accesses(usages)
        commands.dependencies(for: accesses).encodeBarriers(in: encoder, at: .encoder)
        command(&self)
        commands.record(accesses, source: .encoder)
    }

    public mutating func setComputePipelineState(_ pipelineState: any MTLComputePipelineState) {
        let identifier = ObjectIdentifier(pipelineState)
        guard boundPipeline != identifier else { return }
        boundPipeline = identifier
        residency.retain(computePipeline: pipelineState)
        encoder.setComputePipelineState(pipelineState)
    }

    public mutating func setArgumentTable(_ table: (any MTL4ArgumentTable)?) {
        if let table { residency.retain(table: table) }
        encoder.setArgumentTable(table)
    }

    public func setThreadgroupMemoryLength(_ length: Int, atIndex index: Int) { encoder.setThreadgroupMemoryLength(length, index: index) }

    public func setImageblockWidth(_ width: Int, height: Int) { encoder.setImageblockSize(width: width, height: height) }

    public func dispatchThreads(_ threadsPerGrid: MTLSize, threadsPerThreadgroup: MTLSize) { encoder.dispatchThreads(threadsPerGrid: threadsPerGrid, threadsPerThreadgroup: threadsPerThreadgroup) }

    public func dispatchThreadgroups(_ threadgroupsPerGrid: MTLSize, threadsPerThreadgroup: MTLSize) {
        encoder.dispatchThreadgroups(threadgroupsPerGrid: threadgroupsPerGrid, threadsPerThreadgroup: threadsPerThreadgroup)
    }

    public mutating func copy(from sourceBuffer: any MTLBuffer, sourceOffset: Int, to destinationBuffer: any MTLBuffer, destinationOffset: Int, size: Int) {
        residency.retain(sourceBuffer)
        residency.retain(destinationBuffer)
        encoder.copy(sourceBuffer: sourceBuffer, sourceOffset: sourceOffset, destinationBuffer: destinationBuffer, destinationOffset: destinationOffset, size: size)
    }

    public mutating func copy(from sourceTexture: any MTLTexture, to destinationTexture: any MTLTexture) {
        residency.retain(sourceTexture)
        residency.retain(destinationTexture)
        encoder.copy(sourceTexture: sourceTexture, destinationTexture: destinationTexture)
    }

    public mutating func fill(buffer: any MTLBuffer, range: Range<Int>, value: UInt8) {
        residency.retain(buffer)
        encoder.fill(buffer: buffer, range: range, value: value)
    }

    public mutating func executeCommands(buffer: any MTLIndirectCommandBuffer, range: Range<Int>) {
        residency.retain(buffer)
        encoder.executeCommands(buffer: buffer, range: range)
    }

    public func barrier(afterEncoderStages: MTLStages, beforeEncoderStages: MTLStages, visibilityOptions: MTL4VisibilityOptions = [.device]) {
        encoder.barrier(afterEncoderStages: afterEncoderStages, beforeEncoderStages: beforeEncoderStages, visibilityOptions: visibilityOptions)
    }

    public func barrier(afterQueueStages: MTLStages, beforeStages: MTLStages, visibilityOptions: MTL4VisibilityOptions = [.device]) {
        encoder.barrier(afterQueueStages: afterQueueStages, beforeStages: beforeStages, visibilityOptions: visibilityOptions)
    }

    public func barrier(afterStages: MTLStages, beforeQueueStages: MTLStages, visibilityOptions: MTL4VisibilityOptions = [.device]) {
        encoder.barrier(afterStages: afterStages, beforeQueueStages: beforeQueueStages, visibilityOptions: visibilityOptions)
    }

    public mutating func updateFence(_ fence: any MTLFence, afterEncoderStages: MTLStages) {
        residency.retain(fence: fence)
        encoder.updateFence(fence, afterEncoderStages: afterEncoderStages)
    }

    public mutating func waitForFence(_ fence: any MTLFence, beforeEncoderStages: MTLStages) {
        residency.retain(fence: fence)
        encoder.waitForFence(fence, beforeEncoderStages: beforeEncoderStages)
    }

    public mutating func writeTimestamp(counterHeap: any MTL4CounterHeap, index: Int, granularity: MTL4TimestampGranularity = .precise) {
        residency.retain(counterHeap: counterHeap)
        encoder.writeTimestamp(granularity: granularity, counterHeap: counterHeap, index: index)
    }
}

public struct MachineLearningPassScope: ~Copyable, ~Sendable, RecordingScope {
    public let encoder: any MTL4MachineLearningCommandEncoder
    private var residency: RecordingResidency

    init(encoder: any MTL4MachineLearningCommandEncoder, residency: consuming RecordingResidency) {
        self.encoder = encoder
        self.residency = residency
    }

    fileprivate mutating func takeResidency() -> RecordingResidency { exchange(&residency, with: RecordingResidency()) }

    public mutating func setPipelineState(_ pipelineState: any MTL4MachineLearningPipelineState) {
        residency.retain(pipelineState)
        encoder.setPipelineState(pipelineState)
    }

    public mutating func setArgumentTable(_ table: (any MTL4ArgumentTable)?) {
        if let table { residency.retain(table: table) }
        encoder.setArgumentTable(table)
    }

    public mutating func dispatchNetwork(intermediatesHeap heap: any MTLHeap) {
        residency.retain(heap)
        encoder.dispatchNetwork(intermediatesHeap: heap)
    }

    public func barrier(afterEncoderStages: MTLStages, beforeEncoderStages: MTLStages, visibilityOptions: MTL4VisibilityOptions = [.device]) {
        encoder.barrier(afterEncoderStages: afterEncoderStages, beforeEncoderStages: beforeEncoderStages, visibilityOptions: visibilityOptions)
    }

    public func barrier(afterQueueStages: MTLStages, beforeStages: MTLStages, visibilityOptions: MTL4VisibilityOptions = [.device]) {
        encoder.barrier(afterQueueStages: afterQueueStages, beforeStages: beforeStages, visibilityOptions: visibilityOptions)
    }
}

public struct PassGraph: ~Copyable, ~Sendable {
    // --- [STATE]

    public let commandQueue: any MTL4CommandQueue
    public let commandBuffer: any MTL4CommandBuffer
    public var scratch: ScratchArena
    public var argumentTables: ArgumentTablePool
    public var residency = RecordingResidency()
    var measurements: PassMeasurements?
    let history: FrameHistory
    var submittedHistory: [ObjectIdentifier: @Sendable () -> Void] = [:]
    private var tracker: BarrierTracker
    private var fences: FencePool

    init(
        commandQueue: any MTL4CommandQueue, commandBuffer: any MTL4CommandBuffer, scratch: consuming ScratchArena, argumentTables: consuming ArgumentTablePool, fences: consuming FencePool,
        tracker: BarrierTracker, history: FrameHistory
    ) {
        self.commandQueue = commandQueue
        self.commandBuffer = commandBuffer
        self.scratch = scratch
        self.argumentTables = argumentTables
        self.fences = fences
        self.tracker = tracker
        self.history = history
    }

    // --- [BINDINGS]

    public mutating func argumentTable(
        buffers: [BufferBinding] = [], textures: [(any MTLTexture)?] = [], samplers: [(any MTLSamplerState)?] = []
    ) throws(DomainError<MetalPipelineReason>) -> any MTL4ArgumentTable { try argumentTables.acquire(residency: &residency, buffers: buffers, textures: textures, samplers: samplers) }

    // --- [PASSES]

    public mutating func renderPass<Value>(
        descriptor: MTL4RenderPassDescriptor, label: String? = nil, usages: [PassResourceUsage] = [], _ body: (inout RenderPassScope) throws(DomainError<MetalPipelineReason>) -> Value
    ) throws(DomainError<MetalPipelineReason>) -> Value {
        let colors = (0..<8).compactMap { index in descriptor.colorAttachments[index] as MTLRenderPassAttachmentDescriptor? }
        let attachments = colors + [descriptor.depthAttachment, descriptor.stencilAttachment].compactMap { $0 as MTLRenderPassAttachmentDescriptor? }
        _ = descriptor.rasterizationRateMap.map { residency.retain(rasterizationRateMap: $0) }
        let visibility = descriptor.visibilityResultBuffer.map { PassResourceUsage(resource: $0, access: .write(stages: .fragment)) }
        let attachmentUsages = attachments.flatMap { attachment in
            [
                attachment.texture.map { PassResourceUsage(resource: $0, access: attachment.loadAction == .load ? .readWrite(stages: .fragment) : .write(stages: .fragment)) },
                attachment.resolveTexture.map { PassResourceUsage(resource: $0, access: .write(stages: .fragment)) }
            ].compactMap(\.self)
        }
        let recording = try preparePass(usages + attachmentUsages + [visibility].compactMap(\.self))
        switch commandBuffer.makeRenderCommandEncoder(descriptor: descriptor) {
        case let encoder?: return try executePass(encoder: encoder, label: label, recording: recording, makeScope: RenderPassScope.init, body)
        case nil: throw .init(subject: label ?? "RenderPass", reason: .resourceCreationFailed("MTL4RenderCommandEncoder"))
        }
    }

    public mutating func computePass<Value>(
        label: String? = nil, usages: [PassResourceUsage] = [], _ body: (inout ComputePassScope) throws(DomainError<MetalPipelineReason>) -> Value
    ) throws(DomainError<MetalPipelineReason>) -> Value {
        let recording = try preparePass(usages)
        switch commandBuffer.makeComputeCommandEncoder() {
        case let encoder?: return try executePass(encoder: encoder, label: label, recording: recording, makeScope: ComputePassScope.init, body)
        case nil: throw .init(subject: label ?? "ComputePass", reason: .resourceCreationFailed("MTL4ComputeCommandEncoder"))
        }
    }

    public mutating func machineLearningPass<Value>(
        label: String? = nil, usages: [PassResourceUsage] = [], _ body: (inout MachineLearningPassScope) throws(DomainError<MetalPipelineReason>) -> Value
    ) throws(DomainError<MetalPipelineReason>) -> Value {
        let recording = try preparePass(usages)
        switch commandBuffer.makeMachineLearningCommandEncoder() {
        case let encoder?: return try executePass(encoder: encoder, label: label, recording: recording, makeScope: MachineLearningPassScope.init, body)
        case nil: throw .init(subject: label ?? "MachineLearningPass", reason: .resourceCreationFailed("MTL4MachineLearningCommandEncoder"))
        }
    }

    mutating func metalFXPass(_ effect: NativeMetalFXEffect, usages: [PassResourceUsage]) throws(DomainError<MetalPipelineReason>) {
        let (accesses, dependencies) = try preparePass(usages, effect: effect.identity)
        let fence = try fences.acquire()
        switch (dependencies.barriers.isEmpty, dependencies.fences.isEmpty) {
        case (true, true): ()
        default:
            let encoder: any MTL4ComputeCommandEncoder =
                switch commandBuffer.makeComputeCommandEncoder() {
                case let encoder?: encoder
                case nil: throw .init(subject: "MetalFX", reason: .resourceCreationFailed("MTL4ComputeCommandEncoder"))
                }
            dependencies.encodeBarriers(in: encoder, at: .queue)
            waitForFences(dependencies, in: encoder)
            encoder.updateFence(fence, afterEncoderStages: .dispatch)
            encoder.endEncoding()
        }
        residency.retain(fence: fence)
        residency.retainNative([effect])
        effect.encode(commandBuffer: commandBuffer, fence: fence)
        tracker.record(accesses, source: .metalFX(fence))
    }

    public mutating func writeTimestamp(counterHeap: any MTL4CounterHeap, index: Int) {
        residency.retain(counterHeap: counterHeap)
        commandBuffer.writeTimestamp(counterHeap: counterHeap, index: index)
    }

    // --- [LIFECYCLE]

    consuming func finish() -> FinishedPassGraph {
        FinishedPassGraph(
            scratch: scratch, argumentTables: argumentTables, fences: fences, tracker: tracker, retentions: residency.finalize(), measurements: measurements, submittedHistory: submittedHistory)
    }

    private mutating func preparePass(_ usages: [PassResourceUsage], effect: ObjectIdentifier? = nil) throws(DomainError<MetalPipelineReason>) -> (BarrierTracker.Accesses, BarrierTracker.Dependencies)
    {
        usages.forEach { residency.retain($0.resource) }
        let accesses = BarrierTracker.Accesses(usages, effect: effect)
        let dependencies = tracker.dependencies(for: accesses)
        let aliases = dependencies.fences.values.filter { !$0.aliasStages.isEmpty }
        switch aliases.isEmpty {
        case true: ()
        case false:
            let encoder: any MTL4ComputeCommandEncoder =
                switch commandBuffer.makeComputeCommandEncoder() {
                case let encoder?: encoder
                case nil: throw .init(subject: "PassGraph", reason: .resourceCreationFailed("MTL4ComputeCommandEncoder"))
                }
            aliases.forEach { wait in
                residency.retain(fence: wait.fence)
                encoder.waitForFence(wait.fence, beforeEncoderStages: .dispatch)
            }
            let before = aliases.reduce(MTLStages()) { stages, wait in stages.union(wait.aliasStages) }
            encoder.barrier(afterStages: .dispatch, beforeQueueStages: before, visibilityOptions: .resourceAlias)
            encoder.endEncoding()
        }
        return (accesses, dependencies)
    }

    private mutating func waitForFences(_ dependencies: BarrierTracker.Dependencies, in encoder: any MTL4CommandEncoder) {
        dependencies.fences.values.forEach { wait in
            switch wait.stages.subtracting(wait.aliasStages) {
            case []: ()
            case let stages:
                residency.retain(fence: wait.fence)
                encoder.waitForFence(wait.fence, beforeEncoderStages: stages)
            }
        }
    }

    private mutating func executePass<Encoder: MTL4CommandEncoder, Scope: RecordingScope & ~Copyable, Value>(
        encoder: Encoder, label: String?, recording: (BarrierTracker.Accesses, BarrierTracker.Dependencies), makeScope: (Encoder, consuming RecordingResidency) -> Scope,
        _ body: (inout Scope) throws(DomainError<MetalPipelineReason>) -> Value
    ) throws(DomainError<MetalPipelineReason>) -> Value {
        defer { encoder.endEncoding() }
        encoder.label = label
        let (accesses, dependencies) = recording
        dependencies.encodeBarriers(in: encoder, at: .queue)
        waitForFences(dependencies, in: encoder)
        var scope = makeScope(encoder, exchange(&residency, with: RecordingResidency()))
        defer {
            residency = scope.takeResidency()
            tracker.record(accesses, source: .encoder)
        }
        return try body(&scope)
    }
}

struct FinishedPassGraph: ~Copyable {
    var scratch: ScratchArena
    var argumentTables: ArgumentTablePool
    var fences: FencePool
    var tracker: BarrierTracker
    let retentions: SubmissionRetentions
    let measurements: PassMeasurements?
    let submittedHistory: [ObjectIdentifier: @Sendable () -> Void]
}
