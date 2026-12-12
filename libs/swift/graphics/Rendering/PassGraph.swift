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

enum StorageIdentity: Hashable {
    case allocation(ObjectIdentifier)
    case surface(id: IOSurfaceID, plane: Int)
    case metalFX(ObjectIdentifier)

    private init(root: any MTLAllocation) {
        switch root as? any MTLTexture {
        case let texture?: self = texture.iosurface.map { .surface(id: IOSurfaceGetID($0), plane: texture.iosurfacePlane) } ?? .allocation(ObjectIdentifier(root))
        case nil: self = .allocation(ObjectIdentifier(root))
        }
    }

    static func hazard(for allocation: any MTLAllocation) -> Self {
        let root = storage(of: allocation)
        return switch (root as? any MTLResource)?.heap {
        case let heap? where heap.type == .placement: .allocation(ObjectIdentifier(heap))
        default: Self(root: root)
        }
    }

    static func overlaps(_ first: any MTLAllocation, _ second: any MTLAllocation) -> Bool {
        let lhs = storage(of: first)
        let rhs = storage(of: second)
        return switch (lhs as? any MTLResource, rhs as? any MTLResource) {
        case let (left?, right?) where left.heap?.type == .placement && right.heap === left.heap:
            left.heapOffset <= right.heapOffset ? right.heapOffset - left.heapOffset < left.allocatedSize : left.heapOffset - right.heapOffset < right.allocatedSize
        default: Self(root: lhs) == Self(root: rhs)
        }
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

    struct Dependencies {
        var afterQueue: MTLStages = []
        var beforePass: MTLStages = []
        var fences: [ObjectIdentifier: (fence: any MTLFence, stages: MTLStages)] = [:]

        mutating func include(_ source: Source, after: MTLStages, before: MTLStages) {
            switch source {
            case .encoder:
                afterQueue.formUnion(after)
                beforePass.formUnion(before)
            case .metalFX(let fence):
                let key = ObjectIdentifier(fence)
                fences[key] = (fence, fences[key].map { $0.stages.union(before) } ?? before)
            }
        }
    }

    private struct History {
        var write: (source: Source, stages: MTLStages, ticket: UInt64)?
        var encoderReads: [UInt64: MTLStages] = [:]
        var metalFXReads: [ObjectIdentifier: (fence: any MTLFence, ticket: UInt64)] = [:]

        mutating func discard(completedThrough completed: UInt64) -> Bool {
            write = write.flatMap { access in access.ticket > completed ? access : nil }
            encoderReads = encoderReads.filter { ticket, _ in ticket > completed }
            metalFXReads = metalFXReads.filter { _, access in access.ticket > completed }
            return write == nil && encoderReads.isEmpty && metalFXReads.isEmpty
        }
    }

    private var history: [StorageIdentity: History] = [:]
    private var ticket: UInt64 = 0
    private var completedThrough: UInt64 = 0

    mutating func beginSubmission(completedThrough completed: UInt64) {
        ticket += 1
        guard completed > completedThrough else { return }
        completedThrough = completed
        history.keys.filter { resource in history[resource]?.discard(completedThrough: completed) == true }.forEach { history[$0] = nil }
    }

    mutating func discardHistory() { history.removeAll(keepingCapacity: true) }

    static func accesses(for usages: [PassResourceUsage]) -> [StorageIdentity: Access] {
        Dictionary(
            usages.lazy.flatMap { usage in
                let access = Access(reads: usage.access.readStages, writes: usage.access.writeStages)
                let primary = CollectionOfOne((StorageIdentity.hazard(for: usage.resource), access))
                let planes = (usage.resource as? any MTLTensor)?.auxiliaryPlanes ?? []
                return chain(primary, planes.lazy.compactMap { $0.buffer.map { (StorageIdentity.hazard(for: $0), access) } })
            }, uniquingKeysWith: { first, next in first.union(next) })
    }

    func dependencies(for accesses: [StorageIdentity: Access]) -> Dependencies {
        var dependencies = Dependencies()
        for (resource, access) in accesses where !access.stages.isEmpty {
            guard let previous = history[resource] else { continue }
            if let write = previous.write { dependencies.include(write.source, after: write.stages, before: access.stages) }
            if !access.writes.isEmpty {
                let readers = previous.encoderReads.values.reduce(MTLStages()) { stages, reads in stages.union(reads) }
                if !readers.isEmpty { dependencies.include(.encoder, after: readers, before: access.writes) }
                for reader in previous.metalFXReads.values { dependencies.include(.metalFX(reader.fence), after: [], before: access.writes) }
            }
        }
        return dependencies
    }

    mutating func record(_ accesses: [StorageIdentity: Access], source: Source) {
        for (resource, access) in accesses {
            if !access.writes.isEmpty { history[resource] = History(write: (source, access.writes, ticket)) }
            let reads = access.reads.subtracting(access.writes)
            if !reads.isEmpty {
                switch source {
                case .encoder: history[resource, default: History()].encoderReads[ticket, default: []].formUnion(reads)
                case .metalFX(let fence): history[resource, default: History()].metalFXReads[ObjectIdentifier(fence)] = (fence, ticket)
                }
            }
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

    init(encoder: any MTL4ComputeCommandEncoder, residency: consuming RecordingResidency) {
        self.encoder = encoder
        self.residency = residency
    }

    fileprivate mutating func takeResidency() -> RecordingResidency { exchange(&residency, with: RecordingResidency()) }

    // --- [DISPATCH_AND_BLIT]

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
        guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: descriptor) else {
            throw .init(subject: label ?? "RenderPass", reason: .resourceCreationFailed("MTL4RenderCommandEncoder"))
        }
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
        return try executePass(encoder: encoder, label: label, usages: usages + attachmentUsages + [visibility].compactMap(\.self), makeScope: RenderPassScope.init, body)
    }

    public mutating func computePass<Value>(
        label: String? = nil, usages: [PassResourceUsage] = [], _ body: (inout ComputePassScope) throws(DomainError<MetalPipelineReason>) -> Value
    ) throws(DomainError<MetalPipelineReason>) -> Value {
        guard let encoder = commandBuffer.makeComputeCommandEncoder() else { throw .init(subject: label ?? "ComputePass", reason: .resourceCreationFailed("MTL4ComputeCommandEncoder")) }
        return try executePass(encoder: encoder, label: label, usages: usages, makeScope: ComputePassScope.init, body)
    }

    public mutating func machineLearningPass<Value>(
        label: String? = nil, usages: [PassResourceUsage] = [], _ body: (inout MachineLearningPassScope) throws(DomainError<MetalPipelineReason>) -> Value
    ) throws(DomainError<MetalPipelineReason>) -> Value {
        guard let encoder = commandBuffer.makeMachineLearningCommandEncoder() else {
            throw .init(subject: label ?? "MachineLearningPass", reason: .resourceCreationFailed("MTL4MachineLearningCommandEncoder"))
        }
        return try executePass(encoder: encoder, label: label, usages: usages, makeScope: MachineLearningPassScope.init, body)
    }

    mutating func metalFXPass(_ effect: NativeMetalFXEffect, usages: [PassResourceUsage]) throws(DomainError<MetalPipelineReason>) {
        usages.forEach { usage in residency.retain(usage.resource) }
        var accesses = BarrierTracker.accesses(for: usages)
        accesses[.metalFX(effect.identity)] = BarrierTracker.Access(reads: .dispatch, writes: .dispatch)
        let dependencies = tracker.dependencies(for: accesses)
        let fence = try fences.acquire()
        switch (dependencies.afterQueue.isEmpty, dependencies.fences.isEmpty) {
        case (true, true): ()
        default:
            let encoder: any MTL4ComputeCommandEncoder =
                switch commandBuffer.makeComputeCommandEncoder() {
                case let encoder?: encoder
                case nil: throw .init(subject: "MetalFX", reason: .resourceCreationFailed("MTL4ComputeCommandEncoder"))
                }
            switch dependencies.afterQueue {
            case []: ()
            case let stages: encoder.barrier(afterQueueStages: stages, beforeStages: .dispatch, visibilityOptions: [.device])
            }
            dependencies.fences.values.forEach { dependency in
                residency.retain(fence: dependency.fence)
                encoder.waitForFence(dependency.fence, beforeEncoderStages: .dispatch)
            }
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

    private mutating func executePass<Encoder: MTL4CommandEncoder, Scope: RecordingScope & ~Copyable, Value>(
        encoder: Encoder, label: String?, usages: [PassResourceUsage], makeScope: (Encoder, consuming RecordingResidency) -> Scope,
        _ body: (inout Scope) throws(DomainError<MetalPipelineReason>) -> Value
    ) throws(DomainError<MetalPipelineReason>) -> Value {
        defer { encoder.endEncoding() }
        encoder.label = label
        usages.forEach { usage in residency.retain(usage.resource) }
        let accesses = BarrierTracker.accesses(for: usages)
        let dependencies = tracker.dependencies(for: accesses)
        if !dependencies.afterQueue.isEmpty { encoder.barrier(afterQueueStages: dependencies.afterQueue, beforeStages: dependencies.beforePass, visibilityOptions: [.device]) }
        dependencies.fences.values.forEach { dependency in
            residency.retain(fence: dependency.fence)
            encoder.waitForFence(dependency.fence, beforeEncoderStages: dependency.stages)
        }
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
