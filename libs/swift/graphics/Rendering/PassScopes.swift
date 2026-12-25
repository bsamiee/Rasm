@unsafe @preconcurrency public import Metal

// --- [TYPES] ---------------------------------------------------------------------------

protocol RecordingScope: ~Copyable {
    var accesses: BarrierTracker.Accesses { get }
    var recordingFailure: RenderingError? { get }
    var residency: RecordingResidency { get set }
}

extension RecordingScope where Self: ~Copyable { var recordingFailure: RenderingError? { nil } }

public struct RenderPassScope: ~Copyable, ~Sendable, RecordingScope {
    public let encoder: any MTL4RenderCommandEncoder
    var residency: RecordingResidency
    private let queue: BarrierTracker
    private let attachments: [StorageIdentity.Region]
    private var commands = BarrierTracker()
    private(set) var accesses: BarrierTracker.Accesses

    init(encoder: any MTL4RenderCommandEncoder, residency: consuming RecordingResidency, queue: BarrierTracker, accesses: BarrierTracker.Accesses, attachments: [StorageIdentity.Region]) {
        self.encoder = encoder
        self.residency = residency
        self.queue = queue
        self.accesses = accesses
        self.attachments = attachments
    }

    // --- [CONFIGURATION]

    public mutating func setRenderPipelineState(_ pipelineState: any MTLRenderPipelineState) {
        residency.retain(renderPipeline: pipelineState)
        encoder.setRenderPipelineState(pipelineState)
    }

    public mutating func setDepthStencilState(_ state: (any MTLDepthStencilState)?) {
        _ = state.map { residency.retain(depthStencilState: $0) }
        encoder.setDepthStencilState(state)
    }

    public mutating func setArgumentTable(_ table: (any MTL4ArgumentTable)?, atStages stages: MTLRenderStages) {
        _ = table.map { residency.retain(table: $0) }
        encoder.setArgumentTable(table, stages: stages)
    }

    // --- [COMMANDS]

    package mutating func prepareDraw(_ usages: [PassResourceUsage]) throws(RenderingError) {
        switch usages.first(where: { StorageIdentity.overlaps($0.storageRegions, attachments) }) {
        case .some: throw .unmet(.disjointStorage)
        case nil: try commands.prepareCommand(usages, in: encoder, following: queue, accessed: &accesses, residency: &residency)
        }
    }

    public mutating func drawPrimitives(primitiveType: MTLPrimitiveType, indirectBuffer: any MTLBuffer, indirectOffset: Int = 0, usages: [PassResourceUsage] = []) throws(RenderingError) {
        let arguments = try PassResourceUsage(
            buffer: indirectBuffer, offset: indirectOffset, length: MemoryLayout<MTLDrawPrimitivesIndirectArguments>.size, access: .read(stages: .vertex),
            alignment: MemoryLayout<MTLDrawPrimitivesIndirectArguments>.alignment)
        try prepareDraw([arguments] + usages)
        encoder.drawPrimitives(primitiveType: primitiveType, indirectBuffer: indirectBuffer.gpuAddress + UInt64(indirectOffset))
    }

    public mutating func drawIndexedPrimitives(
        primitiveType: MTLPrimitiveType, indexType: MTLIndexType, indexBuffer: any MTLBuffer, indices: Range<Int>, instanceCount: Int = 1, baseVertex: Int = 0, baseInstance: Int = 0,
        usages: [PassResourceUsage] = []
    ) throws(RenderingError) {
        let bytes = try indexBytes(indices, in: indexBuffer, type: indexType)
        try prepareDraw([PassResourceUsage(buffer: indexBuffer, bytes: bytes, access: .read(stages: .vertex))] + usages)
        encoder.drawIndexedPrimitives(
            primitiveType: primitiveType, indexCount: indices.count, indexType: indexType, indexBuffer: indexBuffer.gpuAddress + UInt64(bytes.lowerBound), indexBufferLength: bytes.count,
            instanceCount: instanceCount, baseVertex: baseVertex, baseInstance: baseInstance)
    }

    public mutating func drawIndexedPrimitives(
        primitiveType: MTLPrimitiveType, indexType: MTLIndexType, indexBuffer: any MTLBuffer, indices: Range<Int>, indirectBuffer: any MTLBuffer, indirectOffset: Int = 0,
        usages: [PassResourceUsage] = []
    ) throws(RenderingError) {
        let bytes = try indexBytes(indices, in: indexBuffer, type: indexType)
        let arguments = try PassResourceUsage(
            buffer: indirectBuffer, offset: indirectOffset, length: MemoryLayout<MTLDrawIndexedPrimitivesIndirectArguments>.size, access: .read(stages: .vertex),
            alignment: MemoryLayout<MTLDrawIndexedPrimitivesIndirectArguments>.alignment)
        try prepareDraw([PassResourceUsage(buffer: indexBuffer, bytes: bytes, access: .read(stages: .vertex)), arguments] + usages)
        encoder.drawIndexedPrimitives(
            primitiveType: primitiveType, indexType: indexType, indexBuffer: indexBuffer.gpuAddress + UInt64(bytes.lowerBound), indexBufferLength: bytes.count,
            indirectBuffer: indirectBuffer.gpuAddress + UInt64(indirectOffset))
    }

    private func indexBytes(_ indices: Range<Int>, in buffer: any MTLBuffer, type: MTLIndexType) throws(RenderingError) -> Range<Int> {
        let stride =
            switch type {
            case .uint16: MemoryLayout<UInt16>.stride
            case .uint32: MemoryLayout<UInt32>.stride
            @unknown default: throw .unmet(.parameters)
            }
        return switch indices.lowerBound {
        case 0... where indices.upperBound <= buffer.length / stride && buffer.gpuAddress.isMultiple(of: UInt64(stride)): (indices.lowerBound * stride)..<(indices.upperBound * stride)
        default: throw .unmet(.region)
        }
    }

    public mutating func executeCommands(buffer: any MTLIndirectCommandBuffer, range: Range<Int>, usages: [PassResourceUsage]) throws(RenderingError) {
        try buffer.validateExecution(range)
        try prepareDraw([PassResourceUsage(resource: buffer, access: .read(stages: [.vertex, .object, .mesh]))] + usages)
        encoder.executeCommands(buffer: buffer, range: range)
    }

    public mutating func executeCommands(buffer: any MTLIndirectCommandBuffer, rangeBuffer: any MTLBuffer, usages: [PassResourceUsage], rangeOffset: Int = 0) throws(RenderingError) {
        let stages: MTLStages = [.vertex, .object, .mesh]
        let range = try PassResourceUsage(
            buffer: rangeBuffer, offset: rangeOffset, length: MemoryLayout<MTLIndirectCommandBufferExecutionRange>.size, access: .read(stages: stages),
            alignment: MemoryLayout<MTLIndirectCommandBufferExecutionRange>.alignment)
        try prepareDraw([PassResourceUsage(resource: buffer, access: .read(stages: stages)), range] + usages)
        encoder.executeCommands(buffer: buffer, indirectBuffer: rangeBuffer.gpuAddress + UInt64(rangeOffset))
    }

    public mutating func writeTimestamp(after stage: MTLRenderStages, counterHeap: any MTL4CounterHeap, index: Int, granularity: MTL4TimestampGranularity = .precise) {
        residency.retain(counterHeap: counterHeap)
        encoder.writeTimestamp(granularity: granularity, after: stage, counterHeap: counterHeap, index: index)
    }

    // --- [SYNCHRONIZATION]

    public func barrier(afterEncoderStages: MTLStages, beforeEncoderStages: MTLStages, visibilityOptions: MTL4VisibilityOptions = [.device]) throws(RenderingError) {
        try BarrierTracker.validate(afterEncoderStages, stages: BarrierTracker.renderStages.subtracting([.fragment, .tile]))
        try BarrierTracker.validate(beforeEncoderStages, stages: BarrierTracker.renderStages)
        encoder.barrier(afterEncoderStages: afterEncoderStages, beforeEncoderStages: beforeEncoderStages, visibilityOptions: visibilityOptions)
    }

    public mutating func updateFence(_ fence: any MTLFence, afterEncoderStages: MTLStages) throws(RenderingError) {
        try BarrierTracker.validate(afterEncoderStages, stages: BarrierTracker.renderStages)
        residency.retain(fence: fence)
        encoder.updateFence(fence, afterEncoderStages: afterEncoderStages)
    }

    public mutating func waitForFence(_ fence: any MTLFence, beforeEncoderStages: MTLStages) throws(RenderingError) {
        try BarrierTracker.validate(beforeEncoderStages, stages: BarrierTracker.renderStages)
        residency.retain(fence: fence)
        encoder.waitForFence(fence, beforeEncoderStages: beforeEncoderStages)
    }
}

public struct ComputePassScope: ~Copyable, ~Sendable, RecordingScope {
    public let encoder: any MTL4ComputeCommandEncoder
    var residency: RecordingResidency
    private let queue: BarrierTracker
    private var commands = BarrierTracker()
    private(set) var accesses: BarrierTracker.Accesses
    private(set) var recordingFailure: RenderingError?

    init(encoder: any MTL4ComputeCommandEncoder, residency: consuming RecordingResidency, queue: BarrierTracker, accesses: BarrierTracker.Accesses) {
        self.encoder = encoder
        self.residency = residency
        self.queue = queue
        self.accesses = accesses
    }

    // --- [CONFIGURATION]

    public mutating func setComputePipelineState(_ pipelineState: any MTLComputePipelineState) {
        residency.retain(computePipeline: pipelineState)
        encoder.setComputePipelineState(pipelineState)
    }

    public mutating func setArgumentTable(_ table: (any MTL4ArgumentTable)?) {
        _ = table.map { residency.retain(table: $0) }
        encoder.setArgumentTable(table)
    }

    // --- [COMMANDS]

    package mutating func encode(accessing usages: [PassResourceUsage], _ command: (inout Self) -> Void) {
        do throws(RenderingError) { try record(accessing: usages, command) } catch { recordingFailure = recordingFailure ?? error }
    }

    private mutating func record(accessing usages: [PassResourceUsage], _ command: (inout Self) -> Void) throws(RenderingError) {
        try commands.prepareCommand(usages, in: encoder, following: queue, accessed: &accesses, residency: &residency)
        command(&self)
    }

    public mutating func copy(from sourceBuffer: any MTLBuffer, sourceOffset: Int, to destinationBuffer: any MTLBuffer, destinationOffset: Int, size: Int) {
        do throws(RenderingError) {
            let source = try PassResourceUsage(buffer: sourceBuffer, offset: sourceOffset, length: size, access: .read(stages: .blit))
            let target = try PassResourceUsage(buffer: destinationBuffer, offset: destinationOffset, length: size, access: .write(stages: .blit))
            switch size {
            case 0: ()
            case _ where StorageIdentity.overlaps(source.storageRegions, target.storageRegions): throw .unmet(.disjointStorage)
            default:
                encode(accessing: [source, target]) { scope in
                    scope.encoder.copy(sourceBuffer: sourceBuffer, sourceOffset: sourceOffset, destinationBuffer: destinationBuffer, destinationOffset: destinationOffset, size: size)
                }
            }
        } catch { recordingFailure = recordingFailure ?? error }
    }

    public mutating func copy(from sourceTexture: any MTLTexture, to destinationTexture: any MTLTexture) {
        switch sourceTexture {
        case let source where source.canCopy(to: destinationTexture):
            let usages = [PassResourceUsage(resource: source, access: .read(stages: .blit)), PassResourceUsage(resource: destinationTexture, access: .write(stages: .blit))]
            encode(accessing: usages) { $0.encoder.copy(sourceTexture: source, destinationTexture: destinationTexture) }
        default: recordingFailure = recordingFailure ?? .unmet(.parameters)
        }
    }

    public mutating func copy(from sourceTexture: any MTLTexture, to destinationTexture: any MTLTexture, at origin: MTLOrigin) {
        let size = MTLSize(width: sourceTexture.width, height: sourceTexture.height, depth: sourceTexture.depth)
        let isContained =
            origin.x >= 0 && origin.y >= 0 && origin.z >= 0 && origin.x + size.width <= destinationTexture.width && origin.y + size.height <= destinationTexture.height
            && origin.z + size.depth <= destinationTexture.depth
        switch isContained && sourceTexture.pixelFormat == destinationTexture.pixelFormat && sourceTexture.device === destinationTexture.device {
        case true:
            let usages = [PassResourceUsage(resource: sourceTexture, access: .read(stages: .blit)), PassResourceUsage(resource: destinationTexture, access: .write(stages: .blit))]
            encode(accessing: usages) { scope in
                scope.encoder.copy(
                    sourceTexture: sourceTexture, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0), sourceSize: size, destinationTexture: destinationTexture,
                    destinationSlice: 0, destinationLevel: 0, destinationOrigin: origin)
            }
        case false: recordingFailure = recordingFailure ?? .unmet(.region)
        }
    }

    public mutating func fill(buffer: any MTLBuffer, range: Range<Int>, value: UInt8) {
        switch (range.lowerBound, range.upperBound) {
        case (0...buffer.length, 0...buffer.length) where range.isEmpty: ()
        case (0...buffer.length, 0...buffer.length):
            encode(accessing: [PassResourceUsage(buffer: buffer, bytes: range, access: .write(stages: .blit))]) { $0.encoder.fill(buffer: buffer, range: range, value: value) }
        default: recordingFailure = recordingFailure ?? .unmet(.region)
        }
    }

    public mutating func executeCommands(buffer: any MTLIndirectCommandBuffer, range: Range<Int>, usages: [PassResourceUsage]) throws(RenderingError) {
        try buffer.validateExecution(range)
        try record(accessing: [PassResourceUsage(resource: buffer, access: .read(stages: .dispatch))] + usages) { $0.encoder.executeCommands(buffer: buffer, range: range) }
    }

    public mutating func executeCommands(buffer: any MTLIndirectCommandBuffer, rangeBuffer: any MTLBuffer, usages: [PassResourceUsage], rangeOffset: Int = 0) throws(RenderingError) {
        let range = try PassResourceUsage(
            buffer: rangeBuffer, offset: rangeOffset, length: MemoryLayout<MTLIndirectCommandBufferExecutionRange>.size, access: .read(stages: .dispatch),
            alignment: MemoryLayout<MTLIndirectCommandBufferExecutionRange>.alignment)
        try record(accessing: [PassResourceUsage(resource: buffer, access: .read(stages: .dispatch)), range] + usages) { scope in
            scope.encoder.executeCommands(buffer: buffer, indirectBuffer: rangeBuffer.gpuAddress + UInt64(rangeOffset))
        }
    }

    public mutating func writeTimestamp(counterHeap: any MTL4CounterHeap, index: Int, granularity: MTL4TimestampGranularity = .precise) {
        residency.retain(counterHeap: counterHeap)
        encoder.writeTimestamp(granularity: granularity, counterHeap: counterHeap, index: index)
    }

    // --- [SYNCHRONIZATION]

    public func barrier(afterEncoderStages: MTLStages, beforeEncoderStages: MTLStages, visibilityOptions: MTL4VisibilityOptions = [.device]) throws(RenderingError) {
        try BarrierTracker.validate(afterEncoderStages.union(beforeEncoderStages), stages: BarrierTracker.computeStages)
        encoder.barrier(afterEncoderStages: afterEncoderStages, beforeEncoderStages: beforeEncoderStages, visibilityOptions: visibilityOptions)
    }

    public mutating func updateFence(_ fence: any MTLFence, afterEncoderStages: MTLStages) throws(RenderingError) {
        try BarrierTracker.validate(afterEncoderStages, stages: BarrierTracker.computeStages)
        residency.retain(fence: fence)
        encoder.updateFence(fence, afterEncoderStages: afterEncoderStages)
    }

    public mutating func waitForFence(_ fence: any MTLFence, beforeEncoderStages: MTLStages) throws(RenderingError) {
        try BarrierTracker.validate(beforeEncoderStages, stages: BarrierTracker.computeStages)
        residency.retain(fence: fence)
        encoder.waitForFence(fence, beforeEncoderStages: beforeEncoderStages)
    }
}

public struct MachineLearningPassScope: ~Copyable, ~Sendable, RecordingScope {
    public let encoder: any MTL4MachineLearningCommandEncoder
    var residency: RecordingResidency
    let accesses: BarrierTracker.Accesses

    init(encoder: any MTL4MachineLearningCommandEncoder, residency: consuming RecordingResidency, queue _: BarrierTracker, accesses: BarrierTracker.Accesses) {
        self.encoder = encoder
        self.residency = residency
        self.accesses = accesses
    }

    public mutating func setPipelineState(_ pipelineState: any MTL4MachineLearningPipelineState) {
        residency.retain(pipelineState)
        encoder.setPipelineState(pipelineState)
    }

    public mutating func setArgumentTable(_ table: (any MTL4ArgumentTable)?) {
        _ = table.map { residency.retain(table: $0) }
        encoder.setArgumentTable(table)
    }

    public mutating func dispatchNetwork(intermediatesHeap heap: any MTLHeap) {
        residency.retain(heap)
        encoder.dispatchNetwork(intermediatesHeap: heap)
    }

    public func barrier(afterEncoderStages: MTLStages, beforeEncoderStages: MTLStages, visibilityOptions: MTL4VisibilityOptions = [.device]) throws(RenderingError) {
        try BarrierTracker.validate(afterEncoderStages.union(beforeEncoderStages), stages: BarrierTracker.machineLearningStages)
        encoder.barrier(afterEncoderStages: afterEncoderStages, beforeEncoderStages: beforeEncoderStages, visibilityOptions: visibilityOptions)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension MTLIndirectCommandBuffer {
    fileprivate func validateExecution(_ range: Range<Int>) throws(RenderingError) {
        try RenderingError.require((0...size).contains(range.lowerBound) && (0...size).contains(range.upperBound), .capacity(range.upperBound, limit: size))
    }
}
