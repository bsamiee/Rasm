internal import Encoding
@unsafe @preconcurrency public import Metal

// --- [TYPES] ---------------------------------------------------------------------------

public protocol PassScope: ~Copyable {
    associatedtype Encoder: MTL4CommandEncoder

    static var stages: MTLStages { get }
    static var awaitableStages: MTLStages { get }

    var encoder: Encoder { get }

    mutating func retain(object: any AnyObject & Sendable)
}

extension PassScope where Self: ~Copyable {
    public static var awaitableStages: MTLStages { stages }

    public func barrier(afterEncoderStages: MTLStages, beforeEncoderStages: MTLStages, visibilityOptions: MTL4VisibilityOptions = [.device]) throws(RenderingError) {
        try RenderingError.require(Self.awaitableStages.isSuperset(of: afterEncoderStages), .encoderStages(Self.awaitableStages))
        try RenderingError.require(Self.stages.isSuperset(of: beforeEncoderStages), .encoderStages(Self.stages))
        encoder.barrier(afterEncoderStages: afterEncoderStages, beforeEncoderStages: beforeEncoderStages, visibilityOptions: visibilityOptions)
    }

    public mutating func updateFence(_ fence: any MTLFence, afterEncoderStages: MTLStages) throws(RenderingError) {
        try RenderingError.require(Self.stages.isSuperset(of: afterEncoderStages), .encoderStages(Self.stages))
        retain(object: fence)
        encoder.updateFence(fence, afterEncoderStages: afterEncoderStages)
    }

    public mutating func waitForFence(_ fence: any MTLFence, beforeEncoderStages: MTLStages) throws(RenderingError) {
        try RenderingError.require(Self.stages.isSuperset(of: beforeEncoderStages), .encoderStages(Self.stages))
        retain(object: fence)
        encoder.waitForFence(fence, beforeEncoderStages: beforeEncoderStages)
    }
}

protocol RecordingScope: PassScope, ~Copyable { var recording: PassRecording { get set } }

extension RecordingScope where Self: ~Copyable {
    fileprivate mutating func prepare(_ usages: [PassResourceUsage]) throws(RenderingError) { try recording.prepare(usages, in: encoder, for: Self.self) }

    mutating func order(_ usages: [PassResourceUsage]) throws(RenderingError) {
        try recording.barriers(for: usages, awaiting: Self.awaitableStages).encode(in: encoder, at: .encoder, fence: recording.fence)
    }

    fileprivate mutating func attempt(_ work: (inout Self) throws(RenderingError) -> Void) { do throws(RenderingError) { try work(&self) } catch { recording.fail(error) } }
}

public struct RenderPassScope: ~Copyable, ~Sendable, RecordingScope {
    public static var stages: MTLStages { [.vertex, .object, .mesh, .fragment, .tile] }
    public static var awaitableStages: MTLStages { [.vertex, .object, .mesh] }

    public let encoder: any MTL4RenderCommandEncoder
    var recording: PassRecording

    init(encoder: any MTL4RenderCommandEncoder, recording: consuming PassRecording) {
        self.encoder = encoder
        self.recording = recording
    }

    // --- [CONFIGURATION]

    public mutating func retain(object: any AnyObject & Sendable) { recording.residency.retain(object: object) }

    public mutating func setRenderPipelineState(_ pipelineState: any MTLRenderPipelineState) {
        recording.residency.retain(pipelineState)
        encoder.setRenderPipelineState(pipelineState)
    }

    public mutating func setDepthStencilState(_ state: (any MTLDepthStencilState)?) {
        state.map { retain(object: $0) }
        encoder.setDepthStencilState(state)
    }

    public mutating func setArgumentTable(_ table: (any MTL4ArgumentTable)?, atStages stages: MTLRenderStages) {
        table.map { table in recording.residency.retain(table) }
        encoder.setArgumentTable(table, stages: stages)
    }

    // --- [COMMANDS]

    public mutating func draw(_ draw: Pass.Draw, usages: [PassResourceUsage] = []) throws(RenderingError) {
        try prepare(draw.usages() + usages)
        draw.encode(in: encoder)
    }

    public mutating func executeCommands(buffer: any MTLIndirectCommandBuffer, range: Range<Int>, usages: [PassResourceUsage]) throws(RenderingError) {
        try prepare([buffer.usage(of: range, stages: Self.awaitableStages)] + usages)
        encoder.executeCommands(buffer: buffer, range: range)
    }

    public mutating func executeCommands(buffer: any MTLIndirectCommandBuffer, rangeBuffer: any MTLBuffer, usages: [PassResourceUsage], rangeOffset: Int = 0) throws(RenderingError) {
        let range = try PassResourceUsage(arguments: MTLIndirectCommandBufferExecutionRange.self, in: rangeBuffer, at: rangeOffset, stages: Self.awaitableStages)
        try prepare([PassResourceUsage(resource: buffer, access: .read(stages: Self.awaitableStages)), range] + usages)
        encoder.executeCommands(buffer: buffer, indirectBuffer: rangeBuffer.gpuAddress + UInt64(rangeOffset))
    }

    public mutating func writeTimestamp(after stage: MTLRenderStages, counterHeap: any MTL4CounterHeap, index: Int, granularity: MTL4TimestampGranularity = .precise) {
        attempt { scope throws(RenderingError) in
            try RenderingError.require((0..<counterHeap.count).contains(index), .region)
            scope.recording.residency.retain(counterHeap)
            scope.encoder.writeTimestamp(granularity: granularity, after: stage, counterHeap: counterHeap, index: index)
        }
    }
}

public struct ComputePassScope: ~Copyable, ~Sendable, RecordingScope {
    public static var stages: MTLStages { [.dispatch, .blit, .accelerationStructure] }

    public let encoder: any MTL4ComputeCommandEncoder
    private var pipelineState: (any MTLComputePipelineState)?
    var recording: PassRecording

    init(encoder: any MTL4ComputeCommandEncoder, recording: consuming PassRecording) {
        self.encoder = encoder
        self.recording = recording
    }

    // --- [CONFIGURATION]

    public mutating func retain(object: any AnyObject & Sendable) { recording.residency.retain(object: object) }

    public mutating func setComputePipelineState(_ pipelineState: any MTLComputePipelineState) {
        recording.residency.retain(pipelineState)
        self.pipelineState = pipelineState
        encoder.setComputePipelineState(pipelineState)
    }

    public mutating func setArgumentTable(_ table: (any MTL4ArgumentTable)?) {
        table.map { table in recording.residency.retain(table) }
        encoder.setArgumentTable(table)
    }

    // --- [COMMANDS]

    public mutating func copy(from source: any MTLBuffer, sourceOffset: Int, to target: any MTLBuffer, destinationOffset: Int, size: Int) {
        perform(.buffer(source, from: sourceOffset, to: target, at: destinationOffset, size: size))
    }

    public mutating func copy(
        from source: any MTLTexture, region: MTLRegion? = nil, sourceLevel: Int = 0, sourceSlice: Int = 0, to target: any MTLTexture, at origin: MTLOrigin? = nil, destinationLevel: Int = 0,
        destinationSlice: Int = 0
    ) { perform(Transfer(copying: source, region: region, level: sourceLevel, slice: sourceSlice, to: target, at: origin, destinationLevel: destinationLevel, destinationSlice: destinationSlice)) }

    public mutating func copy(from source: TensorSlice, to target: TensorSlice) { perform(.tensor(source, to: target)) }
    public mutating func fill(buffer: any MTLBuffer, range: Range<Int>, value: UInt8) { perform(.fill(buffer, range: range, value: value)) }

    public mutating func executeCommands(buffer: any MTLIndirectCommandBuffer, range: Range<Int>, usages: [PassResourceUsage]) throws(RenderingError) {
        try prepare([buffer.usage(of: range, stages: .dispatch)] + usages)
        encoder.executeCommands(buffer: buffer, range: range)
    }

    public mutating func executeCommands(buffer: any MTLIndirectCommandBuffer, rangeBuffer: any MTLBuffer, usages: [PassResourceUsage], rangeOffset: Int = 0) throws(RenderingError) {
        let range = try PassResourceUsage(arguments: MTLIndirectCommandBufferExecutionRange.self, in: rangeBuffer, at: rangeOffset, stages: .dispatch)
        try prepare([PassResourceUsage(resource: buffer, access: .read(stages: .dispatch)), range] + usages)
        encoder.executeCommands(buffer: buffer, indirectBuffer: rangeBuffer.gpuAddress + UInt64(rangeOffset))
    }

    private mutating func perform(_ transfer: Transfer) {
        attempt { scope throws(RenderingError) in
            let usages = try transfer.usages()
            switch usages.first {
            case nil: ()
            case .some:
                try scope.prepare(usages)
                transfer.encode(in: scope.encoder)
            }
        }
    }

    // --- [TIMESTAMPS]

    public mutating func writeTimestamp(counterHeap: any MTL4CounterHeap, index: Int, granularity: MTL4TimestampGranularity = .precise) {
        attempt { scope throws(RenderingError) in
            try RenderingError.require((0..<counterHeap.count).contains(index), .region)
            switch (granularity, scope.encoder.stages().contains(.dispatch)) {
            case (.precise, false): try scope.prime()
            default: ()
            }
            scope.recording.residency.retain(counterHeap)
            scope.encoder.writeTimestamp(granularity: granularity, counterHeap: counterHeap, index: index)
        }
    }

    private mutating func prime() throws(RenderingError) {
        let device = try RenderingError.require(pipelineState?.device ?? encoder.commandBuffer?.device, or: .unavailable(.device))
        let renderer = try recording.renderer.value(orMaking: { () throws(RenderingError) in try Renderer.shared(for: device) })
        let primer = try renderer.pipelineLibrary().prepared(ComputeRequest("rendering_timestamp_primer", reflects: false))
        recording.residency.retain(primer)
        encoder.setComputePipelineState(primer)
        encoder.dispatchThreadgroups(threadgroupsPerGrid: .one, threadsPerThreadgroup: .one)
        encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: [.device])
        pipelineState.map(encoder.setComputePipelineState)
    }
}

public struct MachineLearningPassScope: ~Copyable, ~Sendable, RecordingScope {
    public static var stages: MTLStages { .machineLearning }

    public let encoder: any MTL4MachineLearningCommandEncoder
    var recording: PassRecording

    init(encoder: any MTL4MachineLearningCommandEncoder, recording: consuming PassRecording) {
        self.encoder = encoder
        self.recording = recording
    }

    public mutating func retain(object: any AnyObject & Sendable) { recording.residency.retain(object: object) }

    public mutating func setPipelineState(_ pipelineState: any MTL4MachineLearningPipelineState) {
        recording.residency.retain(pipelineState)
        encoder.setPipelineState(pipelineState)
    }

    public mutating func setArgumentTable(_ table: (any MTL4ArgumentTable)?) {
        table.map { table in recording.residency.retain(table) }
        encoder.setArgumentTable(table)
    }

    public mutating func dispatchNetwork(intermediatesHeap heap: any MTLHeap) {
        recording.residency.retain(heap)
        encoder.dispatchNetwork(intermediatesHeap: heap)
    }
}

struct PassRecording: ~Copyable {
    var residency: RecordingResidency
    let renderer: Renderer?
    fileprivate let fence: any MTLFence
    private let attachments: [StorageIdentity.Region]
    private(set) var queue: BarrierTracker
    private(set) var accesses: BarrierTracker.Accesses
    private(set) var failure: RenderingError?
    private var commands = BarrierTracker()
    private var command = BarrierTracker.Accesses()

    init(residency: consuming RecordingResidency, renderer: Renderer?, queue: BarrierTracker, fence: any MTLFence, accesses: BarrierTracker.Accesses, attachments: [StorageIdentity.Region]) {
        self.residency = residency
        (self.renderer, self.queue, self.fence, self.accesses, self.attachments) = (renderer, queue, fence, accesses, attachments)
    }

    fileprivate mutating func barriers(for usages: [PassResourceUsage], awaiting stages: MTLStages) throws(RenderingError) -> BarrierTracker.Barriers {
        command.replace(with: usages)
        let earlier = commands.barriers(for: command)
        try RenderingError.require(stages.isSuperset(of: earlier.producers), .encoderStages(stages))
        commands.record(command)
        return earlier
    }

    fileprivate mutating func prepare<Scope: PassScope & ~Copyable>(_ usages: [PassResourceUsage], in encoder: any MTL4CommandEncoder, for _: Scope.Type) throws(RenderingError) {
        do throws(RenderingError) {
            try PassResourceUsage.validate(usages, stages: Scope.stages)
            try RenderingError.require(attachments.isEmpty || !usages.contains { usage in StorageIdentity.overlaps(usage.storageRegions, attachments) }, .disjointStorage)
            let earlier = try barriers(for: usages, awaiting: Scope.awaitableStages)
            usages.forEach { usage in
                residency.retain(usage.resource)
                queue.mapPages(of: usage.resource)
            }
            queue.barriers(for: accesses.include(command)).encode(in: encoder, at: .queue, fence: fence)
            earlier.encode(in: encoder, at: .encoder, fence: fence)
        } catch {
            fail(error)
            throw error
        }
    }

    fileprivate mutating func fail(_ error: RenderingError) { failure = failure ?? error }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension MTLIndexType {
    var stride: Int { self == .uint16 ? MemoryLayout<UInt16>.stride : MemoryLayout<UInt32>.stride }

    func bytes(of indices: Range<Int>, in buffer: any MTLBuffer) throws(RenderingError) -> Range<Int> {
        try RenderingError.require(indices.lowerBound >= 0 && indices.upperBound <= buffer.length / stride && buffer.gpuAddress.isMultiple(of: UInt64(stride)), .region)
        return (indices.lowerBound * stride)..<(indices.upperBound * stride)
    }
}

extension MTLIndirectCommandBuffer {
    fileprivate func usage(of range: Range<Int>, stages: MTLStages) throws(RenderingError) -> PassResourceUsage {
        try RenderingError.require(range.lowerBound >= 0 && range.upperBound <= size, .capacity(range.upperBound, limit: size))
        return PassResourceUsage(resource: self, access: .read(stages: stages))
    }
}
