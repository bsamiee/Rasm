internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct QueueEventWait: Sendable {
    public let event: any MTLSharedEvent
    public let value: UInt64
    public var timeout: Duration = .seconds(4)

    var isSatisfied: Bool { event.signaledValue >= value }
}

@MemberwiseInit(.public) public struct QueueEventSignal: Sendable {
    public let event: any MTLSharedEvent
    public let value: UInt64
}

package final class TextureExchange: Sendable {
    private let first: any MTLTexture
    private let second: any MTLTexture
    private let turns = Atomic<Int>(0)

    package init(_ first: any MTLTexture, _ second: any MTLTexture) {
        self.first = first
        self.second = second
    }

    fileprivate func textures(after steps: Int) -> (held: any MTLTexture, next: any MTLTexture) { (turns.load(ordering: .acquiring) &+ steps).isMultiple(of: 2) ? (first, second) : (second, first) }

    fileprivate func advance(by steps: Int) { turns.wrappingAdd(steps, ordering: .releasing) }
}

public struct PassGraph: ~Copyable, ~Sendable {
    public let commandQueue: any MTL4CommandQueue
    public let commandBuffer: any MTL4CommandBuffer
    public package(set) var scratch: ScratchArena
    public package(set) var argumentTables: ArgumentTablePool
    public package(set) var residency = RecordingResidency()
    private let reservedAllocations = Mutex(SubmissionRetentions())
    private var measurements: PassMeasurements?
    private var timestampHeap: (any MTL4CounterHeap)?
    let history: FrameHistory
    var submittedHistory: [ObjectIdentifier: @Sendable () -> Void] = [:]
    private var exchanges: [ObjectIdentifier: Int] = [:]
    private var tracker: BarrierTracker
    private var fences: FencePool
    private var transients: TransientPool
    private var lent: [ObjectIdentifier: (transient: Pass.Transient, buffer: any MTLBuffer)] = [:]
    private let passLimit: Int
    private var passCount = 0

    init(
        commandQueue: any MTL4CommandQueue, commandBuffer: any MTL4CommandBuffer, scratch: consuming ScratchArena, argumentTables: consuming ArgumentTablePool, fences: consuming FencePool,
        transients: consuming TransientPool, tracker: BarrierTracker, history: FrameHistory, timestampHeap: (any MTL4CounterHeap)? = nil, passLimit: Int
    ) {
        self.commandQueue = commandQueue
        self.commandBuffer = commandBuffer
        self.scratch = scratch
        self.argumentTables = argumentTables
        self.fences = fences
        self.transients = transients
        self.tracker = tracker
        self.history = history
        self.timestampHeap = timestampHeap
        self.passLimit = passLimit
    }

    package var historyRevision: UInt64 { history.revision }

    // --- [RESOURCES]

    public mutating func retain(_ allocation: any MTLAllocation) { residency.retain(allocation) }

    public mutating func buffer<Element: BitwiseCopyable>(of _: Element.Type, count: Int, label: String? = nil) throws(RenderingError) -> any MTLBuffer {
        let length = count.multipliedReportingOverflow(by: MemoryLayout<Element>.stride)
        let buffer = try transients.buffer(length: length.overflow ? .max : length.partialValue, label: label)
        residency.retain(buffer)
        return buffer
    }

    mutating func buffer(for transient: Pass.Transient) throws(RenderingError) -> any MTLBuffer {
        switch lent[ObjectIdentifier(transient)] {
        case let held?: return held.buffer
        case nil:
            let made = try buffer(of: UInt8.self, count: transient.bytes, label: transient.label)
            lent[ObjectIdentifier(transient)] = (transient, made)
            return made
        }
    }

    public mutating func texture(_ descriptor: MTLTextureDescriptor, label: String? = nil) throws(RenderingError) -> any MTLTexture {
        let texture = try transients.texture(descriptor, label: label)
        residency.retain(texture)
        return texture
    }

    public mutating func argumentTable(buffers: [BufferBinding] = [], textures: [(any MTLTexture)?] = [], samplers: [(any MTLSamplerState)?] = []) throws(RenderingError) -> any MTL4ArgumentTable {
        try argumentTables.acquire(residency: &residency, buffers: buffers, textures: textures, samplers: samplers)
    }

    package func isPrepared(_ resource: any MTLAllocation) -> Bool { submittedHistory[ObjectIdentifier(resource)] != nil }

    @discardableResult package mutating func prepare<Value>(
        _ resource: any MTLAllocation, onSubmission: @escaping @Sendable () -> Void, _ encode: (inout Self) throws(RenderingError) -> Value
    ) throws(RenderingError) -> Value? {
        let identity = ObjectIdentifier(resource)
        switch submittedHistory[identity] {
        case .some: return nil
        case nil:
            let value = try encode(&self)
            submittedHistory[identity] = onSubmission
            return value
        }
    }

    package mutating func exchange(_ pair: TextureExchange, steps: Int = 1) -> (held: any MTLTexture, next: any MTLTexture) {
        let identity = ObjectIdentifier(pair)
        let taken = exchanges[identity, default: 0]
        exchanges[identity] = taken + steps
        submittedHistory[identity] = { pair.advance(by: taken + steps) }
        return pair.textures(after: taken)
    }

    // --- [PASSES]

    public mutating func renderPass<Value>(
        descriptor: MTL4RenderPassDescriptor, label: String? = nil, attachmentStages: MTLStages = .fragment, usages: [PassResourceUsage] = [],
        _ body: (inout RenderPassScope) throws(RenderingError) -> Value
    ) throws(RenderingError) -> Value {
        let outputs = try RenderAttachments(descriptor, device: commandQueue.device, stages: attachmentStages).usages
        return try renderPass(descriptor: descriptor, label: label, outputs: outputs, usages: usages, body)
    }

    mutating func renderPass<Value>(
        descriptor: MTL4RenderPassDescriptor, label: String?, outputs: [PassResourceUsage], usages: [PassResourceUsage] = [], _ body: (inout RenderPassScope) throws(RenderingError) -> Value
    ) throws(RenderingError) -> Value {
        let attachments = outputs.flatMap(\.storageRegions)
        let inputs = usages.flatMap(\.storageRegions)
        try RenderingError.require(!StorageIdentity.overlaps(attachments, inputs), .disjointStorage)
        let rasterizationRateMap = descriptor.rasterizationRateMap
        switch rasterizationRateMap {
        case let map? where map.device !== commandQueue.device: throw .unmet(.sameDevice)
        case let map?: residency.retain(rasterizationRateMap: map)
        case nil: ()
        }
        let recording = try preparePass(usages + outputs, stages: BarrierTracker.renderStages)
        switch commandBuffer.makeRenderCommandEncoder(descriptor: descriptor) {
        case let encoder?:
            return try executePass(
                encoder: encoder, label: label, recording: recording,
                makeScope: { encoder, residency, queue, accesses in RenderPassScope(encoder: encoder, residency: residency, queue: queue, accesses: accesses, attachments: attachments) }, body)
        case nil: throw .unavailable(.renderEncoder)
        }
    }

    public mutating func computePass<Value>(label: String? = nil, usages: [PassResourceUsage] = [], _ body: (inout ComputePassScope) throws(RenderingError) -> Value) throws(RenderingError) -> Value {
        let recording = try preparePass(usages, stages: BarrierTracker.computeStages)
        switch commandBuffer.makeComputeCommandEncoder() {
        case let encoder?: return try executePass(encoder: encoder, label: label, recording: recording, makeScope: ComputePassScope.init, body)
        case nil: throw .unavailable(.computeEncoder)
        }
    }

    public mutating func machineLearningPass<Value>(
        label: String? = nil, usages: [PassResourceUsage] = [], _ body: (inout MachineLearningPassScope) throws(RenderingError) -> Value
    ) throws(RenderingError) -> Value {
        let recording = try preparePass(usages, stages: .machineLearning)
        switch commandBuffer.makeMachineLearningCommandEncoder() {
        case let encoder?: return try executePass(encoder: encoder, label: label, recording: recording, makeScope: MachineLearningPassScope.init, body)
        case nil: throw .unavailable(.machineLearningEncoder)
        }
    }

    mutating func metalFXPass<Effect: AnyObject & Sendable>(
        _ effect: Effect, fence binding: ReferenceWritableKeyPath<Effect, (any MTLFence)?>, encode: (any MTL4CommandBuffer) -> Void, usages: [PassResourceUsage?]
    ) throws(RenderingError) {
        let usages = usages.compactMap(\.self)
        try PassResourceUsage.validateTextureBindings(usages)
        let supplied = effect[keyPath: binding]
        let fence: any MTLFence =
            switch supplied {
            case let fence? where fence.device === commandQueue.device: fence
            case .some: throw RenderingError.unmet(.sameDevice)
            case nil: try fences.acquire()
            }
        let (accesses, dependencies) = try preparePass(usages, stages: .dispatch, effect: ObjectIdentifier(effect))
        switch (dependencies.barriers.count, dependencies.fences.count) {
        case (0, 0): ()
        default:
            let encoder: any MTL4ComputeCommandEncoder =
                switch commandBuffer.makeComputeCommandEncoder() {
                case let encoder?: encoder
                case nil: throw .unavailable(.computeEncoder)
                }
            var waits = dependencies
            switch supplied {
            case let native?: waits.include(.metalFX(native), after: .dispatch, before: .dispatch, visibility: [])
            case nil: ()
            }
            waits.encodeBarriers(in: encoder, at: .queue)
            waits.encodeFenceWaits(in: encoder, residency: &residency)
            encoder.updateFence(fence, afterEncoderStages: .dispatch)
            encoder.endEncoding()
        }
        residency.retain(fence: fence)
        residency.retainReference(effect)
        switch supplied {
        case .some: encode(commandBuffer)
        case nil:
            effect[keyPath: binding] = fence
            defer { effect[keyPath: binding] = nil }
            encode(commandBuffer)
        }
        tracker.record(accesses, source: .metalFX(fence))
    }

    private mutating func preparePass(
        _ usages: [PassResourceUsage], stages: MTLStages, effect: ObjectIdentifier? = nil
    ) throws(RenderingError) -> (BarrierTracker.Accesses, BarrierTracker.Dependencies) {
        passCount += 1
        try RenderingError.require(passCount <= passLimit, .capacity(passCount, limit: passLimit))
        try BarrierTracker.validate(usages, stages: stages)
        let device = commandQueue.device
        switch usages.first(where: { $0.resource.owningDevice.map { $0 !== device } ?? false }) {
        case .some: throw .unmet(.sameDevice)
        case nil: usages.forEach { residency.retain($0.resource) }
        }
        let accesses = BarrierTracker.Accesses(usages, effect: effect)
        let dependencies = tracker.dependencies(for: accesses)
        let aliases = dependencies.fences.values.filter { !$0.aliasStages.isEmpty }
        switch aliases.count {
        case 0: ()
        default:
            let encoder: any MTL4ComputeCommandEncoder =
                switch commandBuffer.makeComputeCommandEncoder() {
                case let encoder?: encoder
                case nil: throw .unavailable(.computeEncoder)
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

    private mutating func executePass<Encoder: MTL4CommandEncoder, Scope: RecordingScope & ~Copyable, Value>(
        encoder: Encoder, label: String?, recording: (BarrierTracker.Accesses, BarrierTracker.Dependencies),
        makeScope: (Encoder, consuming RecordingResidency, BarrierTracker, BarrierTracker.Accesses) -> Scope, _ body: (inout Scope) throws(RenderingError) -> Value
    ) throws(RenderingError) -> Value {
        defer { encoder.endEncoding() }
        encoder.label = label
        let (accesses, dependencies) = recording
        dependencies.encodeBarriers(in: encoder, at: .queue)
        dependencies.encodeFenceWaits(in: encoder, residency: &residency)
        var scope = makeScope(encoder, Swift::exchange(&residency, with: RecordingResidency()), tracker, accesses)
        defer {
            swap(&residency, &scope.residency)
            tracker.record(scope.accesses, source: .encoder)
        }
        let value = try body(&scope)
        switch scope.recordingFailure {
        case let failure?: throw failure
        case nil: return value
        }
    }

    // --- [TIMESTAMPS]

    public mutating func writeTimestamp(counterHeap: any MTL4CounterHeap, index: Int) {
        residency.retain(counterHeap: counterHeap)
        commandBuffer.writeTimestamp(counterHeap: counterHeap, index: index)
    }

    mutating func measurePasses(labels: [String]) -> PassMeasurements? {
        measurements = try? PassMeasurements(labels: labels, device: commandQueue.device, reusing: timestampHeap)
        timestampHeap = measurements?.heap ?? timestampHeap
        return measurements
    }

    // --- [SUBMISSION]

    package func retainAllocations(_ retentions: SubmissionRetentions) { reservedAllocations.withLock { $0.allocations.append(contentsOf: retentions.allocations) } }

    consuming func finish() -> FinishedPassGraph {
        residency.retain(reservedAllocations.withLock { Swift::exchange(&$0, with: SubmissionRetentions()) }.allocations)
        return FinishedPassGraph(
            scratch: scratch, argumentTables: argumentTables, fences: fences, transients: transients, tracker: tracker, retentions: residency.finalize(), measurements: measurements,
            timestampHeap: timestampHeap, submittedHistory: submittedHistory)
    }
}

struct FinishedPassGraph: ~Copyable {
    var scratch: ScratchArena
    var argumentTables: ArgumentTablePool
    var fences: FencePool
    var transients: TransientPool
    var tracker: BarrierTracker
    let retentions: SubmissionRetentions
    let measurements: PassMeasurements?
    let timestampHeap: (any MTL4CounterHeap)?
    let submittedHistory: [ObjectIdentifier: @Sendable () -> Void]
}
