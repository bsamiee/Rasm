public import Metal
public import MetalFX

// --- [TYPES] ---------------------------------------------------------------------------

public protocol ShaderBindingLayout: Sendable {
    associatedtype Parameters
    static var tableSizes: ArgumentTableSizes { get }
    static func bind(
        _ parameters: borrowing Parameters,
        into table: borrowing ArgumentTableWriter,
        scratch: inout ScratchArena,
        residency: inout RecordingResidency,
    ) throws(MetalPipelineError)
}

// --- [MODELS] --------------------------------------------------------------------------

public enum ResourceID: Hashable, Sendable {
    case explicit(UInt32)
    case allocation(ObjectIdentifier)

    public init(_ rawValue: UInt32) {
        self = .explicit(rawValue)
    }

    public init(_ allocation: any MTLAllocation) {
        self = .allocation(ObjectIdentifier(allocation))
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
    public let resource: ResourceID
    public let access: ResourceAccess

    public init(resource: ResourceID, access: ResourceAccess) {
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

public struct CoreImageHandoff: Sendable {
    public let event: any MTLSharedEvent
    public let signalValue: UInt64?
    public let waitValue: UInt64?

    public init(event: any MTLSharedEvent, signalValue: UInt64? = nil, waitValue: UInt64? = nil) {
        self.event = event
        self.signalValue = signalValue
        self.waitValue = waitValue
    }

    public var queueWait: QueueEventWait? {
        waitValue.map { QueueEventWait(event: event, value: $0) }
    }

    public var queueSignal: QueueEventSignal? {
        signalValue.map { QueueEventSignal(event: event, value: $0) }
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

public struct FencePool: ~Copyable, Sendable {
    private let device: any MTLDevice
    private var pooled: [any MTLFence] = []
    private var external: [any MTLFence] = []
    private var nextIndex = 0

    public init(device: any MTLDevice) {
        self.device = device
    }

    public mutating func reset() {
        nextIndex = 0
        external.removeAll(keepingCapacity: true)
    }

    public mutating func acquire() throws(MetalPipelineError) -> any MTLFence {
        if nextIndex == pooled.count {
            guard let fence = device.makeFence() else {
                throw MetalPipelineError(subject: "FencePool", reason: .resourceCreationFailed("MTLFence"))
            }
            pooled.append(fence)
        }
        let fence = pooled[nextIndex]
        nextIndex += 1
        return fence
    }

    mutating func retain(_ fence: any MTLFence) {
        external.append(fence)
    }
}

private struct BarrierTracker {
    enum Source {
        case encoder(fence: (any MTLFence)?)
        case metalFX(any MTLFence)
    }

    enum Consumer {
        case encoder
        case metalFX
    }

    struct Access {
        let reads: MTLStages
        let writes: MTLStages

        var stages: MTLStages { reads.union(writes) }
    }

    struct Dependencies {
        var afterQueue: MTLStages = []
        var beforePass: MTLStages = []
        var fences: [ObjectIdentifier: (fence: any MTLFence, stages: MTLStages)] = [:]

        mutating func includeQueue(after: MTLStages, before: MTLStages) {
            guard !after.isEmpty else { return }
            afterQueue.formUnion(after)
            beforePass.formUnion(before)
        }

        mutating func includeFence(_ fence: any MTLFence, before stages: MTLStages) {
            let key = ObjectIdentifier(fence)
            fences[key] = (fence, fences[key].map { existing in existing.stages.union(stages) } ?? stages)
        }
    }

    private struct History {
        var write: (source: Source, stages: MTLStages)?
        var encoderReads: MTLStages = []
        var metalFXReads: [ObjectIdentifier: any MTLFence] = [:]
    }

    private var history: [ResourceID: History] = [:]

    static func accesses(for usages: [PassResourceUsage]) -> [ResourceID: Access] {
        Dictionary(
            usages.lazy.map { usage in (usage.resource, Access(reads: usage.access.readStages, writes: usage.access.writeStages)) },
            uniquingKeysWith: { first, second in Access(reads: first.reads.union(second.reads), writes: first.writes.union(second.writes)) },
        )
    }

    func dependencies(for accesses: [ResourceID: Access], consumer: Consumer) -> Dependencies {
        accesses.reduce(into: Dependencies()) { dependencies, entry in
            let (resource, access) = entry
            guard let previous = history[resource], !access.stages.isEmpty else { return }
            if let write = previous.write {
                switch (write.source, consumer) {
                    case (.encoder(.some(let fence)), .metalFX), (.metalFX(let fence), _):
                        dependencies.includeFence(fence, before: access.stages)
                    case (.encoder, _):
                        dependencies.includeQueue(after: write.stages, before: access.stages)
                }
            }
            guard !access.writes.isEmpty else { return }
            dependencies.includeQueue(after: previous.encoderReads, before: access.writes)
            for fence in previous.metalFXReads.values {
                dependencies.includeFence(fence, before: access.writes)
            }
        }
    }

    mutating func record(_ accesses: [ResourceID: Access], source: Source) {
        for (resource, access) in accesses where !access.stages.isEmpty {
            switch (access.writes.isEmpty, source) {
                case (false, _):
                    history[resource] = History(write: (source, access.stages))
                case (true, .encoder):
                    history[resource, default: History()].encoderReads.formUnion(access.reads)
                case (true, .metalFX(let fence)):
                    history[resource, default: History()].metalFXReads[ObjectIdentifier(fence)] = fence
            }
        }
    }
}

private protocol RecordingScope: ~Copyable {
    mutating func takeResidency() -> RecordingResidency
}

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

    fileprivate mutating func takeResidency() -> RecordingResidency {
        exchange(&residency, with: RecordingResidency())
    }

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

    public func setViewport(_ viewport: MTLViewport) {
        encoder.setViewport(viewport)
    }

    public func setScissorRect(_ rect: MTLScissorRect) {
        encoder.setScissorRect(rect)
    }

    public mutating func setArgumentTable(_ table: (any MTL4ArgumentTable)?, atStages stages: MTLRenderStages) {
        if let table { residency.retain(table: table) }
        encoder.setArgumentTable(table, stages: stages)
    }

    // --- [DRAW_AND_BARRIERS]

    public func drawPrimitives(primitiveType: MTLPrimitiveType, vertexStart: Int, vertexCount: Int, instanceCount: Int = 1, baseInstance: Int = 0) {
        encoder.drawPrimitives(primitiveType: primitiveType, vertexStart: vertexStart, vertexCount: vertexCount, instanceCount: instanceCount, baseInstance: baseInstance)
    }

    public func drawPrimitives(primitiveType: MTLPrimitiveType, indirectBuffer: MTLGPUAddress) {
        encoder.drawPrimitives(primitiveType: primitiveType, indirectBuffer: indirectBuffer)
    }

    public func drawIndexedPrimitives(
        primitiveType: MTLPrimitiveType,
        indexCount: Int,
        indexType: MTLIndexType,
        indexBuffer: MTLGPUAddress,
        indexBufferLength: Int,
        instanceCount: Int = 1,
        baseVertex: Int = 0,
        baseInstance: Int = 0,
    ) {
        encoder.drawIndexedPrimitives(
            primitiveType: primitiveType,
            indexCount: indexCount,
            indexType: indexType,
            indexBuffer: indexBuffer,
            indexBufferLength: indexBufferLength,
            instanceCount: instanceCount,
            baseVertex: baseVertex,
            baseInstance: baseInstance,
        )
    }

    public func drawIndexedPrimitives(
        primitiveType: MTLPrimitiveType,
        indexType: MTLIndexType,
        indexBuffer: MTLGPUAddress,
        indexBufferLength: Int,
        indirectBuffer: MTLGPUAddress,
    ) {
        encoder.drawIndexedPrimitives(
            primitiveType: primitiveType,
            indexType: indexType,
            indexBuffer: indexBuffer,
            indexBufferLength: indexBufferLength,
            indirectBuffer: indirectBuffer,
        )
    }

    public mutating func executeCommands(buffer: any MTLIndirectCommandBuffer, range: Range<Int>) {
        residency.retain(buffer)
        encoder.executeCommands(buffer: buffer, range: range)
    }

    public func barrier(
        afterEncoderStages: MTLStages,
        beforeEncoderStages: MTLStages,
        visibilityOptions: MTL4VisibilityOptions = [.device],
    ) throws(MetalPipelineError) {
        guard !afterEncoderStages.contains(.fragment), !afterEncoderStages.contains(.tile) else {
            throw MetalPipelineError(subject: "RenderPassScope", reason: .invalidPassUsage("TBDR forbids .fragment or .tile in afterEncoderStages"))
        }
        encoder.barrier(afterEncoderStages: afterEncoderStages, beforeEncoderStages: beforeEncoderStages, visibilityOptions: visibilityOptions)
    }

    public func barrier(
        afterQueueStages: MTLStages,
        beforeStages: MTLStages,
        visibilityOptions: MTL4VisibilityOptions = [.device],
    ) {
        encoder.barrier(afterQueueStages: afterQueueStages, beforeStages: beforeStages, visibilityOptions: visibilityOptions)
    }

    public func barrier(
        afterStages: MTLStages,
        beforeQueueStages: MTLStages,
        visibilityOptions: MTL4VisibilityOptions = [.device],
    ) {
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

    public mutating func writeTimestamp(
        after stage: MTLRenderStages,
        counterHeap: any MTL4CounterHeap,
        index: Int,
        granularity: MTL4TimestampGranularity = .precise,
    ) {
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

    fileprivate mutating func takeResidency() -> RecordingResidency {
        exchange(&residency, with: RecordingResidency())
    }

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

    public func setThreadgroupMemoryLength(_ length: Int, atIndex index: Int) {
        encoder.setThreadgroupMemoryLength(length, index: index)
    }

    public func setImageblockWidth(_ width: Int, height: Int) {
        encoder.setImageblockSize(width: width, height: height)
    }

    public func dispatchThreads(_ threadsPerGrid: MTLSize, threadsPerThreadgroup: MTLSize) {
        encoder.dispatchThreads(threadsPerGrid: threadsPerGrid, threadsPerThreadgroup: threadsPerThreadgroup)
    }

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

    public func barrier(
        afterEncoderStages: MTLStages,
        beforeEncoderStages: MTLStages,
        visibilityOptions: MTL4VisibilityOptions = [.device],
    ) {
        encoder.barrier(afterEncoderStages: afterEncoderStages, beforeEncoderStages: beforeEncoderStages, visibilityOptions: visibilityOptions)
    }

    public func barrier(
        afterQueueStages: MTLStages,
        beforeStages: MTLStages,
        visibilityOptions: MTL4VisibilityOptions = [.device],
    ) {
        encoder.barrier(afterQueueStages: afterQueueStages, beforeStages: beforeStages, visibilityOptions: visibilityOptions)
    }

    public func barrier(
        afterStages: MTLStages,
        beforeQueueStages: MTLStages,
        visibilityOptions: MTL4VisibilityOptions = [.device],
    ) {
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

    public mutating func writeTimestamp(
        counterHeap: any MTL4CounterHeap,
        index: Int,
        granularity: MTL4TimestampGranularity = .precise,
    ) {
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

    fileprivate mutating func takeResidency() -> RecordingResidency {
        exchange(&residency, with: RecordingResidency())
    }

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

    public func barrier(
        afterEncoderStages: MTLStages,
        beforeEncoderStages: MTLStages,
        visibilityOptions: MTL4VisibilityOptions = [.device],
    ) {
        encoder.barrier(afterEncoderStages: afterEncoderStages, beforeEncoderStages: beforeEncoderStages, visibilityOptions: visibilityOptions)
    }

    public func barrier(
        afterQueueStages: MTLStages,
        beforeStages: MTLStages,
        visibilityOptions: MTL4VisibilityOptions = [.device],
    ) {
        encoder.barrier(afterQueueStages: afterQueueStages, beforeStages: beforeStages, visibilityOptions: visibilityOptions)
    }
}

public struct MetalFXPassScope: ~Copyable, ~Sendable, RecordingScope {
    public let commandBuffer: any MTL4CommandBuffer

    private let fence: any MTLFence
    private var residency: RecordingResidency

    init(commandBuffer: any MTL4CommandBuffer, fence: any MTLFence, residency: consuming RecordingResidency) {
        self.commandBuffer = commandBuffer
        self.fence = fence
        self.residency = residency
    }

    fileprivate mutating func takeResidency() -> RecordingResidency {
        exchange(&residency, with: RecordingResidency())
    }

    public mutating func encode(_ scaler: any MTL4FXSpatialScaler) {
        retainTextures([scaler.colorTexture, scaler.outputTexture])
        scaler.fence = fence
        scaler.encode(commandBuffer: commandBuffer)
    }

    public mutating func encode(_ scaler: any MTL4FXTemporalScaler) {
        retainTextures([
            scaler.colorTexture, scaler.depthTexture, scaler.motionTexture,
            scaler.outputTexture, scaler.exposureTexture, scaler.reactiveMaskTexture,
        ])
        scaler.fence = fence
        scaler.encode(commandBuffer: commandBuffer)
    }

    public mutating func encode(_ scaler: any MTL4FXTemporalDenoisedScaler) {
        retainTextures([
            scaler.colorTexture, scaler.depthTexture, scaler.motionTexture,
            scaler.diffuseAlbedoTexture, scaler.specularAlbedoTexture, scaler.normalTexture,
            scaler.roughnessTexture, scaler.specularHitDistanceTexture, scaler.denoiseStrengthMaskTexture,
            scaler.transparencyOverlayTexture, scaler.outputTexture, scaler.exposureTexture, scaler.reactiveMaskTexture,
        ])
        scaler.fence = fence
        scaler.encode(commandBuffer: commandBuffer)
    }

    public mutating func encode(_ interpolator: any MTL4FXFrameInterpolator) {
        retainTextures([
            interpolator.colorTexture, interpolator.prevColorTexture, interpolator.depthTexture,
            interpolator.motionTexture, interpolator.uiTexture, interpolator.outputTexture,
            interpolator.distortionTexture,
        ])
        interpolator.fence = fence
        interpolator.encode(commandBuffer: commandBuffer)
    }

    private mutating func retainTextures(_ textures: [(any MTLTexture)?]) {
        for case let texture? in textures {
            residency.retain(texture)
        }
    }
}

public struct PassGraph: ~Copyable, ~Sendable {
    // --- [STATE]

    public let commandQueue: any MTL4CommandQueue
    public let commandBuffer: any MTL4CommandBuffer
    public var scratch: ScratchArena
    public var argumentTables: ArgumentTablePool
    public var residency = RecordingResidency()
    private var tracker = BarrierTracker()
    private var fences: FencePool

    public init(
        commandQueue: any MTL4CommandQueue,
        commandBuffer: any MTL4CommandBuffer,
        scratch: consuming ScratchArena,
        argumentTables: consuming ArgumentTablePool,
        fences: consuming FencePool,
    ) {
        self.commandQueue = commandQueue
        self.commandBuffer = commandBuffer
        self.scratch = scratch
        self.argumentTables = argumentTables
        self.fences = fences
    }

    // --- [BINDINGS]

    public mutating func bindLayout<Layout: ShaderBindingLayout>(
        _ layout: Layout.Type,
        parameters: borrowing Layout.Parameters,
    ) throws(MetalPipelineError) -> any MTL4ArgumentTable {
        let table = try argumentTables.acquire(sizes: layout.tableSizes)
        let writer = ArgumentTableWriter(table: table)
        try layout.bind(parameters, into: writer, scratch: &scratch, residency: &residency)
        residency.retain(table: table)
        return table
    }

    // --- [PASSES]

    public mutating func renderPass<Value>(
        descriptor: MTL4RenderPassDescriptor,
        label: String? = nil,
        usages: [PassResourceUsage] = [],
        _ body: (inout RenderPassScope) throws(MetalPipelineError) -> Value,
    ) throws(MetalPipelineError) -> Value {
        guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: descriptor) else {
            throw MetalPipelineError(subject: label ?? "RenderPass", reason: .resourceCreationFailed("MTL4RenderCommandEncoder"))
        }
        for index in 0..<8 {
            if let attachment = descriptor.colorAttachments[index] {
                retainAttachment(attachment)
            }
        }
        retainAttachment(descriptor.depthAttachment)
        retainAttachment(descriptor.stencilAttachment)
        if let buffer = descriptor.visibilityResultBuffer { residency.retain(buffer) }
        if let map = descriptor.rasterizationRateMap { residency.retain(rasterizationRateMap: map) }
        return try executePass(encoder: encoder, label: label, usages: usages, makeScope: RenderPassScope.init, body)
    }

    public mutating func computePass<Value>(
        label: String? = nil,
        usages: [PassResourceUsage] = [],
        _ body: (inout ComputePassScope) throws(MetalPipelineError) -> Value,
    ) throws(MetalPipelineError) -> Value {
        guard let encoder = commandBuffer.makeComputeCommandEncoder() else {
            throw MetalPipelineError(subject: label ?? "ComputePass", reason: .resourceCreationFailed("MTL4ComputeCommandEncoder"))
        }
        return try executePass(encoder: encoder, label: label, usages: usages, makeScope: ComputePassScope.init, body)
    }

    public mutating func machineLearningPass<Value>(
        label: String? = nil,
        usages: [PassResourceUsage] = [],
        _ body: (inout MachineLearningPassScope) throws(MetalPipelineError) -> Value,
    ) throws(MetalPipelineError) -> Value {
        guard let encoder = commandBuffer.makeMachineLearningCommandEncoder() else {
            throw MetalPipelineError(subject: label ?? "MachineLearningPass", reason: .resourceCreationFailed("MTL4MachineLearningCommandEncoder"))
        }
        return try executePass(encoder: encoder, label: label, usages: usages, makeScope: MachineLearningPassScope.init, body)
    }

    public mutating func metalFXPass<Value>(
        fence: (any MTLFence)? = nil,
        usages: [PassResourceUsage] = [],
        _ body: (inout MetalFXPassScope) throws(MetalPipelineError) -> Value,
    ) throws(MetalPipelineError) -> Value {
        let accesses = BarrierTracker.accesses(for: usages)
        let dependencies = tracker.dependencies(for: accesses, consumer: .metalFX)
        let activeFence: any MTLFence =
            switch (fence, dependencies.fences.count, dependencies.fences.values.first) {
                case (.some(let explicit), _, _): explicit
                case (nil, 1, .some(let dependency)): dependency.fence
                case (nil, _, _): try fences.acquire()
            }
        if let fence { fences.retain(fence) }

        let needsJoin = !dependencies.afterQueue.isEmpty || dependencies.fences.keys.contains(where: { $0 != ObjectIdentifier(activeFence) })
        if needsJoin {
            guard let encoder = commandBuffer.makeComputeCommandEncoder() else {
                throw MetalPipelineError(subject: "MetalFXPass", reason: .resourceCreationFailed("MTL4ComputeCommandEncoder"))
            }
            if !dependencies.afterQueue.isEmpty {
                encoder.barrier(afterQueueStages: dependencies.afterQueue, beforeStages: .dispatch, visibilityOptions: [.device])
            }
            for dependency in dependencies.fences.values {
                encoder.waitForFence(dependency.fence, beforeEncoderStages: .dispatch)
            }
            encoder.updateFence(activeFence, afterEncoderStages: .dispatch)
            encoder.endEncoding()
        }

        var scope = MetalFXPassScope(commandBuffer: commandBuffer, fence: activeFence, residency: exchange(&residency, with: RecordingResidency()))
        defer {
            residency = scope.takeResidency()
            tracker.record(accesses, source: .metalFX(activeFence))
        }
        return try body(&scope)
    }

    public mutating func writeTimestamp(counterHeap: any MTL4CounterHeap, index: Int) {
        residency.retain(counterHeap: counterHeap)
        commandBuffer.writeTimestamp(counterHeap: counterHeap, index: index)
    }

    // --- [LIFECYCLE]

    private mutating func retainAttachment(_ attachment: MTLRenderPassAttachmentDescriptor) {
        if let texture = attachment.texture { residency.retain(texture) }
        if let texture = attachment.resolveTexture { residency.retain(texture) }
    }

    consuming func finish() -> FinishedPassGraph {
        FinishedPassGraph(scratch: scratch, argumentTables: argumentTables, fences: fences, retentions: residency.finalize())
    }

    private mutating func executePass<Encoder: MTL4CommandEncoder, Scope: RecordingScope & ~Copyable, Value>(
        encoder: Encoder,
        label: String?,
        usages: [PassResourceUsage],
        makeScope: (Encoder, consuming RecordingResidency) -> Scope,
        _ body: (inout Scope) throws(MetalPipelineError) -> Value,
    ) throws(MetalPipelineError) -> Value {
        defer { encoder.endEncoding() }
        encoder.label = label
        let accesses = BarrierTracker.accesses(for: usages)
        let dependencies = tracker.dependencies(for: accesses, consumer: .encoder)
        if !dependencies.afterQueue.isEmpty {
            encoder.barrier(afterQueueStages: dependencies.afterQueue, beforeStages: dependencies.beforePass, visibilityOptions: [.device])
        }
        for dependency in dependencies.fences.values {
            encoder.waitForFence(dependency.fence, beforeEncoderStages: dependency.stages)
        }
        let writtenStages = accesses.values.lazy.filter { access in !access.writes.isEmpty }.reduce(MTLStages()) { stages, access in stages.union(access.stages) }
        let fence = writtenStages.isEmpty ? nil : try fences.acquire()
        var scope = makeScope(encoder, exchange(&residency, with: RecordingResidency()))
        defer {
            residency = scope.takeResidency()
            if let fence {
                encoder.updateFence(fence, afterEncoderStages: writtenStages)
            }
            tracker.record(accesses, source: .encoder(fence: fence))
        }
        return try body(&scope)
    }
}

struct FinishedPassGraph: ~Copyable {
    var scratch: ScratchArena
    var argumentTables: ArgumentTablePool
    var fences: FencePool
    let retentions: SubmissionRetentions
}
