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

struct FrameSlot: ~Copyable, Sendable {
    let allocator: any MTL4CommandAllocator
    let commandBuffer: any MTL4CommandBuffer
    var scratch: ScratchArena
    var argumentTables: ArgumentTablePool
    var transients: TransientPool

    init(device: any MTLDevice, index: Int, label: String, scratch configuration: ScratchArena.Configuration) throws(RenderingError) {
        let descriptor = MTL4CommandAllocatorDescriptor()
        descriptor.label = "\(label).Allocator.\(index)"
        let allocator = try RenderingError.bridging(as: { error in .creationFailed(.commandAllocator(index), error) }) { try device.makeCommandAllocator(descriptor: descriptor) }
        let commandBuffer =
            switch device.makeCommandBuffer() {
            case let buffer?: buffer
            case nil: throw RenderingError.unavailable(.commandBuffer(index))
            }
        self.allocator = allocator
        self.commandBuffer = commandBuffer
        scratch = ScratchArena(device: device, configuration: configuration)
        argumentTables = ArgumentTablePool(device: device, idleFrames: configuration.idleFrameRetention)
        transients = TransientPool(device: device, idleFrames: configuration.idleFrameRetention)
    }

    mutating func begin(label: String?, options: MTL4CommandBufferOptions) {
        allocator.reset()
        scratch.reset()
        argumentTables.reset()
        transients.beginFrame()
        commandBuffer.label = label
        commandBuffer.beginCommandBuffer(allocator: allocator, options: options)
    }

    mutating func discardFrame() {
        scratch.discardFrame()
        transients.discardFrame()
    }

    mutating func removeAll() {
        scratch.removeAll()
        argumentTables.removeAll()
        transients.removeAll()
    }
}

public struct PassGraph: ~Copyable, ~Sendable {
    public let commandQueue: any MTL4CommandQueue
    let history: FrameHistory
    private let fence: any MTLFence
    private let passLimit: Int
    var slot: FrameSlot
    private(set) var tracker: BarrierTracker
    private(set) var measurements: PassMeasurements?
    var submittedHistory: [ObjectIdentifier: @Sendable () -> Void] = [:]
    public package(set) var residency = RecordingResidency()
    private let reservedAllocations = Mutex<[any MTLAllocation]>([])
    private var exchanges: [ObjectIdentifier: Int] = [:]
    private var passCount = 0

    init(commandQueue: any MTL4CommandQueue, slot: consuming FrameSlot, tracker: BarrierTracker, history: FrameHistory, fence: any MTLFence, passLimit: Int) {
        self.commandQueue = commandQueue
        self.slot = slot
        self.tracker = tracker
        self.history = history
        self.fence = fence
        self.passLimit = passLimit
    }

    public var commandBuffer: any MTL4CommandBuffer { slot.commandBuffer }

    public var scratch: ScratchArena {
        borrow { slot.scratch }
        mutate { &slot.scratch }
    }

    // --- [RESOURCES]

    public mutating func retain(_ allocation: any MTLAllocation) { residency.retain(allocation) }

    public mutating func retain(object: any AnyObject & Sendable) { residency.retain(object: object) }

    package func retainAllocations(_ retentions: SubmissionRetentions) { reservedAllocations.withLock { $0.append(contentsOf: retentions.allocations) } }

    public mutating func buffer<Element: BitwiseCopyable>(of _: Element.Type, count: Int, label: String? = nil) throws(RenderingError) -> any MTLBuffer {
        let length = count.multipliedReportingOverflow(by: MemoryLayout<Element>.stride)
        let buffer = try slot.transients.buffer(length: length.overflow ? .max : length.partialValue, label: label)
        residency.retain(buffer)
        return buffer
    }

    mutating func buffer(for transient: Pass.Transient) throws(RenderingError) -> any MTLBuffer {
        let buffer = try slot.transients.buffer(for: transient)
        residency.retain(buffer)
        return buffer
    }

    public mutating func texture(_ descriptor: MTLTextureDescriptor, label: String? = nil) throws(RenderingError) -> any MTLTexture {
        let texture = try slot.transients.texture(descriptor, label: label)
        residency.retain(texture)
        return texture
    }

    public mutating func argumentTable(buffers: [BufferBinding] = [], textures: [(any MTLTexture)?] = [], samplers: [(any MTLSamplerState)?] = []) throws(RenderingError) -> any MTL4ArgumentTable {
        try slot.argumentTables.acquire(residency: &residency, buffers: buffers, textures: textures, samplers: samplers)
    }

    // --- [HISTORY]

    package var historyRevision: UInt64 { history.revision }

    package mutating func onSubmission(of object: AnyObject, _ run: @escaping @Sendable () -> Void) { submittedHistory[ObjectIdentifier(object)] = run }

    package func isPrepared(_ resource: any MTLAllocation) -> Bool { submittedHistory[ObjectIdentifier(resource)] != nil }

    @discardableResult package mutating func prepare<Value>(
        _ resource: any MTLAllocation, onSubmission: @escaping @Sendable () -> Void, _ encode: (inout Self) throws(RenderingError) -> Value
    ) throws(RenderingError) -> Value? {
        switch isPrepared(resource) {
        case true: return nil
        case false:
            let value = try encode(&self)
            self.onSubmission(of: resource, onSubmission)
            return value
        }
    }

    package mutating func exchange(_ pair: TextureExchange, steps: Int = 1) -> (held: any MTLTexture, next: any MTLTexture) {
        let taken = exchanges[ObjectIdentifier(pair), default: 0]
        exchanges[ObjectIdentifier(pair)] = taken + steps
        onSubmission(of: pair) { pair.advance(by: taken + steps) }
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
        try RenderingError.require(!StorageIdentity.overlaps(attachments, usages.flatMap(\.storageRegions)), .disjointStorage)
        descriptor.rasterizationRateMap.map { residency.retain(object: $0) }
        let accesses = try admit(usages + outputs, stages: RenderPassScope.stages)
        return try run(
            commandBuffer.makeRenderCommandEncoder(descriptor: descriptor), or: .renderEncoder, label: label, accesses: accesses,
            { encoder, recording in RenderPassScope(encoder: encoder, attachments: attachments, recording: recording) }, body)
    }

    public mutating func computePass<Value>(label: String? = nil, usages: [PassResourceUsage] = [], _ body: (inout ComputePassScope) throws(RenderingError) -> Value) throws(RenderingError) -> Value {
        let accesses = try admit(usages, stages: ComputePassScope.stages)
        return try run(commandBuffer.makeComputeCommandEncoder(), or: .computeEncoder, label: label, accesses: accesses, ComputePassScope.init, body)
    }

    public mutating func machineLearningPass<Value>(
        label: String? = nil, usages: [PassResourceUsage] = [], _ body: (inout MachineLearningPassScope) throws(RenderingError) -> Value
    ) throws(RenderingError) -> Value {
        let accesses = try admit(usages, stages: MachineLearningPassScope.stages)
        return try run(commandBuffer.makeMachineLearningCommandEncoder(), or: .machineLearningEncoder, label: label, accesses: accesses, MachineLearningPassScope.init, body)
    }

    mutating func metalFXPass<Effect: AnyObject & Sendable>(
        _ effect: Effect, fence binding: ReferenceWritableKeyPath<Effect, (any MTLFence)?>, encode: (any MTL4CommandBuffer) -> Void, usages: [PassResourceUsage?]
    ) throws(RenderingError) {
        let usages = usages.compactMap(\.self)
        try PassResourceUsage.validateTextureBindings(usages)
        let barriers = tracker.barriers(for: try admit(usages, stages: .dispatch))
        let supplied = effect[keyPath: binding]
        switch barriers.isEmpty && supplied == nil {
        case true: ()
        case false:
            try synchronize { [fence] encoder in
                barriers.encode(in: encoder, at: .queue, fence: fence, bridge: .dispatch)
                supplied.map { encoder.waitForFence($0, beforeEncoderStages: .dispatch) }
                encoder.updateFence(fence, afterEncoderStages: .dispatch)
            }
        }
        effect[keyPath: binding] = fence
        encode(commandBuffer)
        effect[keyPath: binding] = supplied
        try supplied.map { supplied throws(RenderingError) in
            residency.retain(object: supplied)
            try synchronize { [fence] encoder in
                encoder.waitForFence(fence, beforeEncoderStages: .dispatch)
                encoder.updateFence(supplied, afterEncoderStages: .dispatch)
            }
        }
        residency.retain(object: effect)
        tracker.record(BarrierTracker.Accesses(usages.map { usage in usage.staged(in: .framework) }))
    }

    private func synchronize(_ encode: (any MTL4ComputeCommandEncoder) -> Void) throws(RenderingError) {
        switch commandBuffer.makeComputeCommandEncoder() {
        case let encoder?:
            encode(encoder)
            encoder.endEncoding()
        case nil: throw .unavailable(.computeEncoder)
        }
    }

    private mutating func admit(_ usages: [PassResourceUsage], stages: MTLStages) throws(RenderingError) -> BarrierTracker.Accesses {
        passCount += 1
        try RenderingError.require(passCount <= passLimit, .capacity(passCount, limit: passLimit))
        try PassResourceUsage.validate(usages, stages: stages)
        usages.forEach { usage in residency.retain(usage.resource) }
        return BarrierTracker.Accesses(usages)
    }

    private mutating func run<Scope: RecordingScope & ~Copyable, Value>(
        _ made: Scope.Encoder?, or missing: RenderingError.Resource, label: String?, accesses: BarrierTracker.Accesses, _ open: (Scope.Encoder, consuming PassRecording) -> Scope,
        _ body: (inout Scope) throws(RenderingError) -> Value
    ) throws(RenderingError) -> Value {
        switch made {
        case nil: throw .unavailable(missing)
        case let encoder?:
            defer { encoder.endEncoding() }
            encoder.label = label
            tracker.barriers(for: accesses).encode(in: encoder, at: .queue, fence: fence, bridge: Scope.bridge)
            var scope = open(encoder, PassRecording(residency: Swift::exchange(&residency, with: RecordingResidency()), queue: tracker, fence: fence, accesses: accesses))
            defer {
                swap(&residency, &scope.recording.residency)
                tracker.record(scope.recording.accesses)
            }
            let value = try body(&scope)
            switch scope.recording.failure {
            case let failure?: throw failure
            case nil: return value
            }
        }
    }

    // --- [TIMESTAMPS]

    public mutating func writeTimestamp(counterHeap: any MTL4CounterHeap, index: Int) {
        residency.retain(counterHeap)
        commandBuffer.writeTimestamp(counterHeap: counterHeap, index: index)
    }

    mutating func measurePasses(labels: [String]) -> PassMeasurements? {
        measurements = try? PassMeasurements(labels: labels, device: commandQueue.device)
        return measurements
    }

    // --- [SUBMISSION]

    mutating func finish() throws(RenderingError) -> SubmissionRetentions {
        residency.retain(reservedAllocations.withLock(\.self))
        residency.retain(slot.scratch.buffers.map { $0 as any MTLAllocation })
        let device = commandQueue.device
        let retentions = residency.retentions
        try RenderingError.require(retentions.resources.allSatisfy { allocation in allocation.owningDevice.map { $0 === device } ?? true }, .sameDevice)
        return retentions
    }
}
