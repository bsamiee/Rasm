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
    static var bridge: MTLStages { MTLStages(rawValue: 1 << awaitableStages.rawValue.trailingZeroBitCount) }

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

struct PassRecording: ~Copyable {
    var residency = RecordingResidency()
    let queue: BarrierTracker
    let fence: any MTLFence
    private(set) var accesses: BarrierTracker.Accesses
    private(set) var failure: RenderingError?
    private var commands = BarrierTracker()
    private var command = BarrierTracker.Accesses()

    init(residency: consuming RecordingResidency, queue: BarrierTracker, fence: any MTLFence, accesses: BarrierTracker.Accesses) {
        self.residency = residency
        self.queue = queue
        self.fence = fence
        self.accesses = accesses
    }

    mutating func prepare<Scope: PassScope & ~Copyable>(_ usages: [PassResourceUsage], in encoder: any MTL4CommandEncoder, for _: Scope.Type) throws(RenderingError) {
        try PassResourceUsage.validate(usages, stages: Scope.stages)
        command.replace(with: usages)
        let earlier = commands.barriers(for: command)
        try RenderingError.require(Scope.awaitableStages.isSuperset(of: earlier.producers), .encoderStages(Scope.awaitableStages))
        queue.barriers(for: accesses.include(command)).encode(in: encoder, at: .queue, fence: fence, bridge: Scope.bridge)
        earlier.encode(in: encoder, at: .encoder, fence: fence, bridge: Scope.bridge)
        usages.forEach { usage in residency.retain(usage.resource) }
        commands.record(command)
    }

    mutating func fail(_ error: RenderingError) { failure = failure ?? error }
}

protocol RecordingScope: PassScope, ~Copyable { var recording: PassRecording { get set } }

public struct RenderPassScope: ~Copyable, ~Sendable, RecordingScope {
    public static var stages: MTLStages { [.vertex, .object, .mesh, .fragment, .tile] }
    public static var awaitableStages: MTLStages { [.vertex, .object, .mesh] }

    public let encoder: any MTL4RenderCommandEncoder
    private let attachments: [StorageIdentity.Region]
    var recording: PassRecording

    init(encoder: any MTL4RenderCommandEncoder, attachments: [StorageIdentity.Region], recording: consuming PassRecording) {
        self.encoder = encoder
        self.attachments = attachments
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

    public mutating func setArgumentTable(_ table: (any MTL4ArgumentTable)?, atStages stages: MTLRenderStages) { encoder.setArgumentTable(table, stages: stages) }

    // --- [COMMANDS]

    package mutating func prepareDraw(_ usages: [PassResourceUsage]) throws(RenderingError) {
        try RenderingError.require(!usages.contains { usage in StorageIdentity.overlaps(usage.storageRegions, attachments) }, .disjointStorage)
        try recording.prepare(usages, in: encoder, for: Self.self)
    }

    public mutating func draw(_ draw: Pass.Draw, usages: [PassResourceUsage] = []) throws(RenderingError) {
        try prepareDraw(try draw.usages() + usages)
        draw.encode(in: encoder)
    }

    public mutating func executeCommands(buffer: any MTLIndirectCommandBuffer, range: Range<Int>, usages: [PassResourceUsage]) throws(RenderingError) {
        try prepareDraw([buffer.usage(of: range, stages: Self.awaitableStages)] + usages)
        encoder.executeCommands(buffer: buffer, range: range)
    }

    public mutating func executeCommands(buffer: any MTLIndirectCommandBuffer, rangeBuffer: any MTLBuffer, usages: [PassResourceUsage], rangeOffset: Int = 0) throws(RenderingError) {
        let range = try PassResourceUsage(arguments: MTLIndirectCommandBufferExecutionRange.self, in: rangeBuffer, at: rangeOffset, stages: Self.awaitableStages)
        try prepareDraw([PassResourceUsage(resource: buffer, access: .read(stages: Self.awaitableStages)), range] + usages)
        encoder.executeCommands(buffer: buffer, indirectBuffer: rangeBuffer.gpuAddress + UInt64(rangeOffset))
    }

    public mutating func writeTimestamp(after stage: MTLRenderStages, counterHeap: any MTL4CounterHeap, index: Int, granularity: MTL4TimestampGranularity = .precise) {
        recording.residency.retain(counterHeap)
        encoder.writeTimestamp(granularity: granularity, after: stage, counterHeap: counterHeap, index: index)
    }
}

public struct ComputePassScope: ~Copyable, ~Sendable, RecordingScope {
    public static var stages: MTLStages { [.dispatch, .blit, .accelerationStructure] }

    public let encoder: any MTL4ComputeCommandEncoder
    private var pipelineState: (any MTLComputePipelineState)?
    private var hasDispatched = false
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

    public mutating func setArgumentTable(_ table: (any MTL4ArgumentTable)?) { encoder.setArgumentTable(table) }

    // --- [COMMANDS]

    mutating func record(accessing usages: [PassResourceUsage], _ command: (inout Self) -> Void) throws(RenderingError) {
        try recording.prepare(usages, in: encoder, for: Self.self)
        command(&self)
        hasDispatched = hasDispatched || usages.contains { usage in usage.access.stages.contains(.dispatch) }
    }

    public mutating func copy(from source: any MTLBuffer, sourceOffset: Int, to target: any MTLBuffer, destinationOffset: Int, size: Int) {
        perform(.buffer(source, from: sourceOffset, to: target, at: destinationOffset, size: size))
    }

    public mutating func copy(from source: any MTLTexture, region: MTLRegion? = nil, to target: any MTLTexture, at origin: MTLOrigin? = nil) {
        perform(.texture(source, region: region, to: target, at: origin))
    }

    public mutating func copy(from source: TensorSlice, to target: TensorSlice) { perform(.tensor(source, to: target)) }

    public mutating func fill(buffer: any MTLBuffer, range: Range<Int>, value: UInt8) { perform(.fill(buffer, range: range, value: value)) }

    private mutating func perform(_ transfer: Transfer) { do throws(RenderingError) { try perform(transfer, accessing: transfer.usages()) } catch { recording.fail(error) } }

    mutating func perform(_ transfer: Transfer, accessing usages: [PassResourceUsage]) throws(RenderingError) {
        switch usages.isEmpty {
        case true: ()
        case false: try record(accessing: usages) { scope in transfer.encode(in: scope.encoder) }
        }
    }

    public mutating func executeCommands(buffer: any MTLIndirectCommandBuffer, range: Range<Int>, usages: [PassResourceUsage]) throws(RenderingError) {
        try record(accessing: [buffer.usage(of: range, stages: .dispatch)] + usages) { scope in scope.encoder.executeCommands(buffer: buffer, range: range) }
    }

    public mutating func executeCommands(buffer: any MTLIndirectCommandBuffer, rangeBuffer: any MTLBuffer, usages: [PassResourceUsage], rangeOffset: Int = 0) throws(RenderingError) {
        let range = try PassResourceUsage(arguments: MTLIndirectCommandBufferExecutionRange.self, in: rangeBuffer, at: rangeOffset, stages: .dispatch)
        try record(accessing: [PassResourceUsage(resource: buffer, access: .read(stages: .dispatch)), range] + usages) { scope in
            scope.encoder.executeCommands(buffer: buffer, indirectBuffer: rangeBuffer.gpuAddress + UInt64(rangeOffset))
        }
    }

    // --- [TIMESTAMPS]

    public mutating func writeTimestamp(counterHeap: any MTL4CounterHeap, index: Int, granularity: MTL4TimestampGranularity = .precise) {
        do throws(RenderingError) {
            switch (granularity, hasDispatched) {
            case (.precise, false): try prime()
            default: ()
            }
            recording.residency.retain(counterHeap)
            encoder.writeTimestamp(granularity: granularity, counterHeap: counterHeap, index: index)
        } catch { recording.fail(error) }
    }

    private mutating func prime() throws(RenderingError) {
        let device = pipelineState?.device ?? encoder.commandBuffer?.device
        let library = try device.map { device throws(RenderingError) in try Renderer.shared(for: device).pipelineLibrary() }
        let one = MTLSize(width: 1, height: 1, depth: 1)
        switch try library?.prepared(ComputeRequest("rendering_timestamp_primer", reflects: false)) {
        case let primer?:
            recording.residency.retain(primer)
            encoder.setComputePipelineState(primer)
            encoder.dispatchThreadgroups(threadgroupsPerGrid: one, threadsPerThreadgroup: one)
            encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: [.device])
            pipelineState.map(encoder.setComputePipelineState)
            hasDispatched = true
        case nil: throw .unavailable(.device)
        }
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

    public mutating func setArgumentTable(_ table: (any MTL4ArgumentTable)?) { encoder.setArgumentTable(table) }

    public mutating func dispatchNetwork(intermediatesHeap heap: any MTLHeap) {
        recording.residency.retain(heap)
        encoder.dispatchNetwork(intermediatesHeap: heap)
    }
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
