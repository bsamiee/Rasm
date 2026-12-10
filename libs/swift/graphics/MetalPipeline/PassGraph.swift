public import Metal
public import MetalFX

// --- [TYPES] ---------------------------------------------------------------------------

public protocol ShaderBindingLayout: Sendable {
    associatedtype Parameters: BitwiseCopyable
    static var tableSizes: ArgumentTableSizes { get }
    static func bind(_ parameters: borrowing Parameters, into table: borrowing ArgumentTableWriter, scratch: inout ScratchArena) throws(MetalPipelineError)
}

// --- [MODELS] --------------------------------------------------------------------------

public struct ResourceID: Hashable, Sendable {
    public let rawValue: UInt32

    public init(_ rawValue: UInt32) {
        self.rawValue = rawValue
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

    var allStages: MTLStages {
        readStages.union(writeStages)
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

public struct CoreImageHandoff: Sendable {
    public let event: any MTLSharedEvent
    public let signalValue: UInt64?
    public let waitValue: UInt64?

    public init(event: any MTLSharedEvent, signalValue: UInt64? = nil, waitValue: UInt64? = nil) {
        self.event = event
        self.signalValue = signalValue
        self.waitValue = waitValue
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

private struct BarrierTracker {
    private var lastWrites: [ResourceID: (passIndex: Int, stages: MTLStages)] = [:]
    private var lastReads: [ResourceID: (passIndex: Int, stages: MTLStages)] = [:]

    mutating func crossPassDependencyStages(for usages: [PassResourceUsage], currentPassIndex: Int) -> (afterQueue: MTLStages, beforePass: MTLStages)? {
        var afterQueue: MTLStages = []
        var beforePass: MTLStages = []
        for usage in usages {
            if let previousWrite = lastWrites[usage.resource], previousWrite.passIndex < currentPassIndex {
                afterQueue.formUnion(previousWrite.stages)
                beforePass.formUnion(usage.access.allStages)
            }
            let writes = usage.access.writeStages
            if !writes.isEmpty, let previousRead = lastReads[usage.resource], previousRead.passIndex < currentPassIndex {
                afterQueue.formUnion(previousRead.stages)
                beforePass.formUnion(writes)
            }
            let reads = usage.access.readStages
            if !reads.isEmpty {
                let merged = lastReads[usage.resource].map { prev in prev.stages.union(reads) } ?? reads
                lastReads[usage.resource] = (passIndex: currentPassIndex, stages: merged)
            }
            if !writes.isEmpty {
                lastWrites[usage.resource] = (passIndex: currentPassIndex, stages: writes)
                lastReads.removeValue(forKey: usage.resource)
            }
        }
        return afterQueue.isEmpty || beforePass.isEmpty ? nil : (afterQueue, beforePass)
    }
}

public struct RenderPassScope: ~Copyable, ~Sendable {
    // --- [STATE]

    public let encoder: any MTL4RenderCommandEncoder
    private var boundPipeline: ObjectIdentifier?
    private var boundDepthStencil: ObjectIdentifier?
    private var boundCullMode: MTLCullMode?
    private var boundWinding: MTLWinding?
    private var boundTriangleFillMode: MTLTriangleFillMode?
    private var boundDepthBias: (bias: Float, slope: Float, clamp: Float)?
    private var boundStencilReference: (front: UInt32, back: UInt32)?

    init(encoder: any MTL4RenderCommandEncoder) {
        self.encoder = encoder
    }

    // --- [CONFIGURATION]

    public mutating func setRenderPipelineState(_ pipelineState: any MTLRenderPipelineState) {
        let identifier = ObjectIdentifier(pipelineState)
        guard boundPipeline != identifier else { return }
        boundPipeline = identifier
        encoder.setRenderPipelineState(pipelineState)
    }

    public mutating func setDepthStencilState(_ state: (any MTLDepthStencilState)?) {
        let identifier = state.map { depthState in ObjectIdentifier(depthState) }
        guard boundDepthStencil != identifier else { return }
        boundDepthStencil = identifier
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

    public func setArgumentTable(_ table: (any MTL4ArgumentTable)?, atStages stages: MTLRenderStages) {
        encoder.setArgumentTable(table, stages: stages)
    }

    // --- [DRAW_AND_BARRIERS]

    public func drawPrimitives(primitiveType: MTLPrimitiveType, vertexStart: Int, vertexCount: Int, instanceCount: Int = 1, baseInstance: Int = 0) {
        encoder.drawPrimitives(primitiveType: primitiveType, vertexStart: vertexStart, vertexCount: vertexCount, instanceCount: instanceCount, baseInstance: baseInstance)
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

    public func executeCommands(buffer: any MTLIndirectCommandBuffer, range: Range<Int>) {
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

    public func updateFence(_ fence: any MTLFence, afterEncoderStages: MTLStages) {
        encoder.updateFence(fence, afterEncoderStages: afterEncoderStages)
    }

    public func waitForFence(_ fence: any MTLFence, beforeEncoderStages: MTLStages) {
        encoder.waitForFence(fence, beforeEncoderStages: beforeEncoderStages)
    }

    public func writeTimestamp(
        after stage: MTLRenderStages,
        counterHeap: any MTL4CounterHeap,
        index: Int,
        granularity: MTL4TimestampGranularity = .precise,
    ) {
        encoder.writeTimestamp(granularity: granularity, after: stage, counterHeap: counterHeap, index: index)
    }
}

public struct ComputePassScope: ~Copyable, ~Sendable {
    // --- [STATE]

    public let encoder: any MTL4ComputeCommandEncoder
    private var boundPipeline: ObjectIdentifier?

    init(encoder: any MTL4ComputeCommandEncoder) {
        self.encoder = encoder
    }

    // --- [DISPATCH_AND_BLIT]

    public mutating func setComputePipelineState(_ pipelineState: any MTLComputePipelineState) {
        let identifier = ObjectIdentifier(pipelineState)
        guard boundPipeline != identifier else { return }
        boundPipeline = identifier
        encoder.setComputePipelineState(pipelineState)
    }

    public func setArgumentTable(_ table: (any MTL4ArgumentTable)?) {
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

    public func copy(from sourceBuffer: any MTLBuffer, sourceOffset: Int, to destinationBuffer: any MTLBuffer, destinationOffset: Int, size: Int) {
        encoder.copy(sourceBuffer: sourceBuffer, sourceOffset: sourceOffset, destinationBuffer: destinationBuffer, destinationOffset: destinationOffset, size: size)
    }

    public func copy(from sourceTexture: any MTLTexture, to destinationTexture: any MTLTexture) {
        encoder.copy(sourceTexture: sourceTexture, destinationTexture: destinationTexture)
    }

    public func fill(buffer: any MTLBuffer, range: Range<Int>, value: UInt8) {
        encoder.fill(buffer: buffer, range: range, value: value)
    }

    public func executeCommands(buffer: any MTLIndirectCommandBuffer, range: Range<Int>) {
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

    public func updateFence(_ fence: any MTLFence, afterEncoderStages: MTLStages) {
        encoder.updateFence(fence, afterEncoderStages: afterEncoderStages)
    }

    public func waitForFence(_ fence: any MTLFence, beforeEncoderStages: MTLStages) {
        encoder.waitForFence(fence, beforeEncoderStages: beforeEncoderStages)
    }

    public func writeTimestamp(
        counterHeap: any MTL4CounterHeap,
        index: Int,
        granularity: MTL4TimestampGranularity = .precise,
    ) {
        encoder.writeTimestamp(granularity: granularity, counterHeap: counterHeap, index: index)
    }
}

public struct MachineLearningPassScope: ~Copyable, ~Sendable {
    public let encoder: any MTL4MachineLearningCommandEncoder

    init(encoder: any MTL4MachineLearningCommandEncoder) {
        self.encoder = encoder
    }

    public func setPipelineState(_ pipelineState: any MTL4MachineLearningPipelineState) {
        encoder.setPipelineState(pipelineState)
    }

    public func setArgumentTable(_ table: (any MTL4ArgumentTable)?) {
        encoder.setArgumentTable(table)
    }

    public func dispatchNetwork(intermediatesHeap heap: any MTLHeap) {
        encoder.dispatchNetwork(intermediatesHeap: heap)
    }
}

public struct MetalFXPassScope: ~Copyable, ~Sendable {
    public let commandBuffer: any MTL4CommandBuffer

    init(commandBuffer: any MTL4CommandBuffer) {
        self.commandBuffer = commandBuffer
    }

    public func encode(_ scaler: any MTL4FXSpatialScaler) {
        scaler.encode(commandBuffer: commandBuffer)
    }

    public func encode(_ scaler: any MTL4FXTemporalScaler) {
        scaler.encode(commandBuffer: commandBuffer)
    }

    public func encode(_ scaler: any MTL4FXTemporalDenoisedScaler) {
        scaler.encode(commandBuffer: commandBuffer)
    }

    public func encode(_ interpolator: any MTL4FXFrameInterpolator) {
        interpolator.encode(commandBuffer: commandBuffer)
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
    private var passIndex = 0

    public init(
        commandQueue: any MTL4CommandQueue,
        commandBuffer: any MTL4CommandBuffer,
        scratch: consuming ScratchArena,
        argumentTables: consuming ArgumentTablePool,
    ) {
        self.commandQueue = commandQueue
        self.commandBuffer = commandBuffer
        self.scratch = scratch
        self.argumentTables = argumentTables
    }

    // --- [BINDINGS]

    public mutating func bindLayout<Layout: ShaderBindingLayout>(
        _ layout: Layout.Type,
        parameters: borrowing Layout.Parameters,
    ) throws(MetalPipelineError) -> any MTL4ArgumentTable {
        let table = try argumentTables.acquire(sizes: layout.tableSizes)
        let writer = ArgumentTableWriter(table: table)
        try layout.bind(parameters, into: writer, scratch: &scratch)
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
        usages: [PassResourceUsage] = [],
        _ body: (inout MetalFXPassScope) throws(MetalPipelineError) -> Value,
    ) throws(MetalPipelineError) -> Value {
        if let barrier = tracker.crossPassDependencyStages(for: usages, currentPassIndex: passIndex),
            let encoder = commandBuffer.makeComputeCommandEncoder()
        {
            encoder.barrier(afterQueueStages: barrier.afterQueue, beforeStages: barrier.beforePass, visibilityOptions: [.device])
            encoder.endEncoding()
        }
        passIndex += 1
        var scope = MetalFXPassScope(commandBuffer: commandBuffer)
        return try body(&scope)
    }

    public mutating func coreImageBarrierPass(
        handoff: CoreImageHandoff,
        usages: [PassResourceUsage] = [],
    ) {
        _ = tracker.crossPassDependencyStages(for: usages, currentPassIndex: passIndex)
        passIndex += 1
        if let signalValue = handoff.signalValue {
            commandQueue.signalEvent(handoff.event, value: signalValue)
        }
        if let waitValue = handoff.waitValue {
            commandQueue.waitForEvent(handoff.event, value: waitValue)
        }
    }

    public func writeTimestamp(counterHeap: any MTL4CounterHeap, index: Int) {
        commandBuffer.writeTimestamp(counterHeap: counterHeap, index: index)
    }

    // --- [LIFECYCLE]

    consuming func finish() -> FinishedPassGraph {
        FinishedPassGraph(scratch: scratch, argumentTables: argumentTables, retentions: residency.finalize())
    }

    private mutating func executePass<Encoder: MTL4CommandEncoder, Scope: ~Copyable, Value>(
        encoder: Encoder,
        label: String?,
        usages: [PassResourceUsage],
        makeScope: (Encoder) -> Scope,
        _ body: (inout Scope) throws(MetalPipelineError) -> Value,
    ) throws(MetalPipelineError) -> Value {
        defer { encoder.endEncoding() }
        if let label {
            encoder.label = label
        }
        if let barrier = tracker.crossPassDependencyStages(for: usages, currentPassIndex: passIndex) {
            encoder.barrier(afterQueueStages: barrier.afterQueue, beforeStages: barrier.beforePass, visibilityOptions: [.device])
        }
        passIndex += 1
        var scope = makeScope(encoder)
        return try body(&scope)
    }
}

struct FinishedPassGraph: ~Copyable {
    var scratch: ScratchArena
    var argumentTables: ArgumentTablePool
    let retentions: SubmissionRetentions
}
