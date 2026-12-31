internal import Encoding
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

final class TextureExchange: Sendable {
    private let first: any MTLTexture
    private let second: any MTLTexture
    private let turns = Atomic<Int>(0)

    init(_ first: any MTLTexture, _ second: any MTLTexture) {
        self.first = first
        self.second = second
    }

    fileprivate func textures(after steps: Int) -> (held: any MTLTexture, next: any MTLTexture) { (turns.load(ordering: .acquiring) &+ steps).isMultiple(of: 2) ? (first, second) : (second, first) }

    fileprivate func advance(by steps: Int) { turns.wrappingAdd(steps, ordering: .releasing) }
}

struct FrameSlot: ~Copyable, Sendable {
    let allocator: any MTL4CommandAllocator
    var scratch: ScratchArena
    var argumentTables: ArgumentTablePool
    var transients: TransientPool

    init(device: any MTLDevice, index: Int, label: String, scratch configuration: ScratchArena.Configuration) throws(RenderingError) {
        let descriptor = MTL4CommandAllocatorDescriptor()
        descriptor.label = "\(label).Allocator.\(index)"
        allocator = try RenderingError.bridging(as: { error in .creationFailed(.commandAllocator(index), error) }, { try device.makeCommandAllocator(descriptor: descriptor) })
        scratch = ScratchArena(device: device, configuration: configuration)
        argumentTables = ArgumentTablePool(device: device, idleFrames: configuration.idleFrameRetention)
        transients = TransientPool(device: device, idleFrames: configuration.idleFrameRetention)
    }

    mutating func begin(_ commandBuffer: any MTL4CommandBuffer, label: String?, options: MTL4CommandBufferOptions) {
        allocator.reset()
        scratch.reset()
        argumentTables.reset()
        transients.beginFrame()
        commandBuffer.label = label
        commandBuffer.beginCommandBuffer(allocator: allocator, options: options)
    }

    mutating func discardFrame() {
        scratch.discardFrame()
        argumentTables.reset()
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
    public let commandBuffer: any MTL4CommandBuffer
    public let historyRevision: UInt64
    let history: FrameHistory
    var defaultLibrary: Pass.Library
    var slot: FrameSlot
    var plans: PlanChanges
    private(set) var tracker: BarrierTracker
    private(set) var measurements: PassMeasurements?
    private(set) var submittedHistory: [ObjectIdentifier: (object: AnyObject, run: @Sendable () -> Void)] = [:]
    public internal(set) var residency = RecordingResidency()
    private let selected: Renderer?
    private let fence: any MTLFence
    private let passLimit: Int
    private let reserved = Mutex<[SubmissionRetentions]>([])
    private var exchanges: [ObjectIdentifier: Int] = [:]
    private var passCount = 0
    private var failure: RenderingError?

    init(
        commandQueue: any MTL4CommandQueue, commandBuffer: any MTL4CommandBuffer, slot: consuming FrameSlot, tracker: BarrierTracker, history: FrameHistory, fence: any MTLFence, passLimit: Int,
        renderer: Renderer? = nil, library: Pass.Library = .rendering
    ) {
        self.commandQueue = commandQueue
        self.commandBuffer = commandBuffer
        self.slot = slot
        self.tracker = tracker
        self.history = history
        (selected, defaultLibrary) = (renderer, library)
        historyRevision = history.revision
        plans = PlanChanges(revision: historyRevision)
        self.fence = fence
        self.passLimit = passLimit
    }

    package var renderer: Renderer { get throws(RenderingError) { try selected.value(orMaking: { () throws(RenderingError) in try Renderer.shared(for: commandQueue.device) }) } }

    public var scratch: ScratchArena {
        borrow { slot.scratch }
        mutate { &slot.scratch }
    }

    // --- [RESOURCES]

    public mutating func retain(_ allocation: any MTLAllocation) {
        tracker.mapPages(of: allocation)
        residency.retain(allocation)
    }

    public mutating func retain(object: any AnyObject & Sendable) { residency.retain(object: object) }

    package func retainAllocations(_ allocations: some Collection<any MTLAllocation>) {
        let retained = SubmissionRetentions(allocations: Array(allocations))
        reserved.withLock { reserved in reserved.append(retained) }
    }

    public mutating func buffer<Element: BitwiseCopyable>(of _: Element.Type, count: Int, label: String? = nil) throws(RenderingError) -> any MTLBuffer {
        let (length, overflows) = count.multipliedReportingOverflow(by: MemoryLayout<Element>.stride)
        let buffer = try slot.transients.buffer(length: overflows ? .max : length, label: label)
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

    package func shared<Value: Sendable>(_ make: () throws(RenderingError) -> Value) throws(RenderingError) -> Value { try history.value(revision: historyRevision, make) }

    public mutating func onSubmission(of object: AnyObject, _ run: @escaping @Sendable () -> Void) { submittedHistory[ObjectIdentifier(object)] = (object, run) }

    package mutating func onCompletion(_ body: @escaping @Sendable () -> Void) { plans.finished.append(body) }

    public func isPrepared(_ object: AnyObject) -> Bool { submittedHistory[ObjectIdentifier(object)] != nil }

    @discardableResult public mutating func prepare<Value>(
        _ object: AnyObject, onSubmission: @escaping @Sendable () -> Void, _ encode: (inout Self) throws(RenderingError) -> Value
    ) throws(RenderingError) -> Value? {
        try isPrepared(object)
            ? nil
            : recording { graph throws(RenderingError) in
                let value = try encode(&graph)
                graph.onSubmission(of: object, onSubmission)
                return value
            }
    }

    mutating func exchange(_ pair: TextureExchange, steps: Int = 1) -> (held: any MTLTexture, next: any MTLTexture) {
        let taken = exchanges[ObjectIdentifier(pair), default: 0]
        let total = taken &+ steps
        exchanges[ObjectIdentifier(pair)] = total
        onSubmission(of: pair) { pair.advance(by: total) }
        return pair.textures(after: taken)
    }

    // --- [PASSES]

    public mutating func renderPass<Value>(
        descriptor: MTL4RenderPassDescriptor, label: String? = nil, attachmentStages: MTLStages = .fragment, usages: [PassResourceUsage] = [],
        _ body: (inout RenderPassScope) throws(RenderingError) -> Value
    ) throws(RenderingError) -> Value {
        let outputs = try RenderAttachments(descriptor, device: commandQueue.device, stages: attachmentStages).usages
        return try renderPass(descriptor: descriptor, label: label, outputs: outputs, usages: usages) { scope, _ throws(RenderingError) in try body(&scope) }
    }

    mutating func renderPass<Value>(
        descriptor: MTL4RenderPassDescriptor, label: String?, outputs: [PassResourceUsage], usages: [PassResourceUsage] = [],
        _ body: (inout RenderPassScope, inout FrameSlot) throws(RenderingError) -> Value
    ) throws(RenderingError) -> Value {
        let attachments = outputs.flatMap(\.storageRegions)
        try RenderingError.require(!StorageIdentity.overlaps(attachments, usages.flatMap(\.storageRegions)), .disjointStorage)
        descriptor.rasterizationRateMap.map { map in residency.retain(object: map) }
        return try run(
            label: label, usages: usages + outputs, attachments: attachments, or: .renderEncoder, { commands in commands.makeRenderCommandEncoder(descriptor: descriptor) }, RenderPassScope.init, body)
    }

    public mutating func computePass<Value>(label: String? = nil, usages: [PassResourceUsage] = [], _ body: (inout ComputePassScope) throws(RenderingError) -> Value) throws(RenderingError) -> Value {
        try computePass(label: label, usages: usages) { scope, _ throws(RenderingError) in try body(&scope) }
    }

    mutating func computePass<Value>(label: String?, usages: [PassResourceUsage], _ body: (inout ComputePassScope, inout FrameSlot) throws(RenderingError) -> Value) throws(RenderingError) -> Value {
        try run(label: label, usages: usages, or: .computeEncoder, { commands in commands.makeComputeCommandEncoder() }, ComputePassScope.init, body)
    }

    public mutating func machineLearningPass<Value>(
        label: String? = nil, usages: [PassResourceUsage] = [], _ body: (inout MachineLearningPassScope) throws(RenderingError) -> Value
    ) throws(RenderingError) -> Value {
        try run(
            label: label, usages: usages, or: .machineLearningEncoder, { commands in commands.makeMachineLearningCommandEncoder() }, MachineLearningPassScope.init,
            { scope, _ throws(RenderingError) in try body(&scope) })
    }

    public mutating func frameworkPass<Value>(
        usages: [PassResourceUsage], after producers: MTLStages = [], _ encode: (any MTL4CommandBuffer, any MTLFence) throws(RenderingError) -> Value
    ) throws(RenderingError) -> Value {
        try recording { graph throws(RenderingError) in
            var barriers = graph.tracker.barriers(for: try graph.admit(usages, stages: .dispatch))
            barriers.include(after: producers, before: .dispatch, visibility: .device)
            barriers.waitForFramework(before: graph.tracker.followsFramework ? .dispatch : [])
            try graph.order(barriers) { [fence = graph.fence] encoder in encoder.updateFence(fence, afterEncoderStages: .dispatch) }
            let value = try encode(graph.commandBuffer, graph.fence)
            graph.tracker.recordFramework(usages)
            return value
        }
    }

    private func order(_ barriers: BarrierTracker.Barriers, _ encode: (any MTL4ComputeCommandEncoder) -> Void = { _ in }) throws(RenderingError) {
        let encoder = try RenderingError.require(commandBuffer.makeComputeCommandEncoder(), or: .unavailable(.computeEncoder))
        barriers.encode(in: encoder, at: .queue, fence: fence)
        encode(encoder)
        encoder.endEncoding()
    }

    private mutating func admit(_ usages: [PassResourceUsage], stages: MTLStages) throws(RenderingError) -> BarrierTracker.Accesses {
        passCount += 1
        try RenderingError.require(passCount <= passLimit, .capacity(passCount, limit: passLimit))
        try PassResourceUsage.validate(usages, stages: stages)
        usages.forEach { usage in retain(usage.resource) }
        let accesses = BarrierTracker.Accesses(usages)
        var bridge = BarrierTracker.Barriers()
        bridge.waitForFramework(before: tracker.barriers(for: accesses).isBridged ? .dispatch : [])
        try (bridge.isEmpty ? nil : bridge).map { bridge throws(RenderingError) in
            try order(bridge)
            tracker.settleFramework()
        }
        return accesses
    }

    private mutating func run<Scope: RecordingScope & ~Copyable, Value>(
        label: String?, usages: [PassResourceUsage], attachments: [StorageIdentity.Region] = [], or missing: RenderingError.Resource, _ make: (any MTL4CommandBuffer) -> Scope.Encoder?,
        _ open: (Scope.Encoder, consuming PassRecording) -> Scope, _ body: (inout Scope, inout FrameSlot) throws(RenderingError) -> Value
    ) throws(RenderingError) -> Value {
        try recording { graph throws(RenderingError) in
            let accesses = try graph.admit(usages, stages: Scope.stages)
            let encoder = try RenderingError.require(make(graph.commandBuffer), or: .unavailable(missing))
            defer { encoder.endEncoding() }
            encoder.label = label
            graph.tracker.barriers(for: accesses).encode(in: encoder, at: .queue, fence: graph.fence)
            let recording = PassRecording(
                residency: Swift::exchange(&graph.residency, with: RecordingResidency()), renderer: graph.selected, queue: graph.tracker, fence: graph.fence, accesses: accesses,
                attachments: attachments)
            var scope = open(encoder, recording)
            defer {
                swap(&graph.residency, &scope.recording.residency)
                graph.tracker = scope.recording.queue
                graph.tracker.record(scope.recording.accesses)
            }
            let value = try body(&scope, &graph.slot)
            try scope.recording.failure?.raise()
            return value
        }
    }

    // --- [TIMESTAMPS]

    public mutating func writeTimestamp(counterHeap: any MTL4CounterHeap, index: Int) {
        switch index {
        case 0..<counterHeap.count:
            residency.retain(counterHeap)
            commandBuffer.writeTimestamp(counterHeap: counterHeap, index: index)
        default: fail(.unmet(.region))
        }
    }

    public mutating func resolveCounterHeap(_ heap: any MTL4CounterHeap, range: Range<Int>, into buffer: any MTLBuffer, offset: Int = 0) throws(RenderingError) {
        try RenderingError.require(range.lowerBound >= 0 && range.upperBound <= heap.count && !range.isEmpty, .region)
        let length = range.count * commandQueue.device.size(ofCounterHeapEntry: heap.type)
        let written = try PassResourceUsage(buffer: buffer, offset: offset, length: length, access: .write(stages: .dispatch), alignment: MemoryLayout<MTL4TimestampHeapEntry>.alignment)
        residency.retain(heap)
        try frameworkPass(usages: [written], after: .all) { commands, fence in
            let place = MTL4BufferRange(bufferAddress: buffer.gpuAddress + UInt64(offset), length: UInt64(length))
            commands.resolveCounterHeap(heap, range: range, buffer: place, fenceToWait: fence, fenceToUpdate: fence)
        }
    }

    mutating func measurePasses(labels: [String]) -> PassMeasurements? {
        measurements = try? PassMeasurements(labels: labels, device: commandQueue.device)
        return measurements
    }

    // --- [SUBMISSION]

    private mutating func fail(_ error: RenderingError) { failure = failure ?? error }

    private func requireRecording() throws(RenderingError) {
        try failure?.raise()
        try RenderingError.require(historyRevision == history.revision, .cancelled)
    }

    mutating func recording<Value>(_ body: (inout Self) throws(RenderingError) -> Value) throws(RenderingError) -> Value {
        try requireRecording()
        do throws(RenderingError) { return try body(&self) } catch {
            fail(error)
            throw error
        }
    }

    mutating func finish() throws(RenderingError) -> SubmissionRetentions {
        try requireRecording()
        reserved.withLock(\.self).flatMap(\.allocations).forEach { allocation in retain(allocation) }
        residency.retain(slot.scratch.touched.map { buffer in buffer as any MTLAllocation })
        residency.retain(object: fence)
        let retentions = residency.retentions
        try RenderingError.require(retentions.resources.allSatisfy { allocation in allocation.owningDevice.map { device in device === commandQueue.device } ?? true }, .sameDevice)
        try plans.reserve(in: history)
        return retentions
    }
}
