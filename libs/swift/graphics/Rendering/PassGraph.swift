internal import Encoding
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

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
    private let reserved = Mutex(SubmissionRetentions())
    private var passCount = 0
    private var failure: RenderingError?

    var remainingPasses: Int { max(passLimit, passCount) - passCount }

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

    public var scratch: ScratchArena {
        borrow { slot.scratch }
        mutate { &slot.scratch }
    }

    package var renderer: Renderer { get throws(RenderingError) { try selected.value(orMaking: { () throws(RenderingError) in try Renderer.shared(for: commandQueue.device) }) } }

    // --- [RESOURCES]

    public mutating func retain(_ allocation: any MTLAllocation) {
        tracker.mapPages(of: allocation)
        residency.retain(allocation)
    }

    public mutating func retain(object: any AnyObject & Sendable) { residency.retain(object: object) }

    mutating func retain(object lease: TransientLease) {
        residency.retain(object: lease)
        onSubmission(of: lease) { lease.submitted() }
    }

    package func retainAllocations(_ allocations: some Collection<any MTLAllocation>) { reserved.withLock { $0.resources.append(contentsOf: allocations) } }

    public mutating func buffer<Element>(of type: Element.Type, count: Int, label: String? = nil) throws(RenderingError) -> any MTLBuffer {
        let length = try commandQueue.device.bufferLength(of: type, count: count)
        let buffer = try slot.transients.buffer(length: length, label: label)
        residency.retain(buffer)
        return buffer
    }

    public mutating func texture(_ descriptor: MTLTextureDescriptor, label: String? = nil) throws(RenderingError) -> any MTLTexture {
        let texture = try slot.transients.texture(descriptor, label: label)
        retain(texture)
        return texture
    }

    public mutating func view(of texture: any MTLTexture, _ descriptor: MTLTextureViewDescriptor) throws(RenderingError) -> any MTLTexture {
        let view = try slot.transients.view(of: texture, descriptor)
        retain(view)
        return view
    }

    public mutating func argumentTable(buffers: [BufferBinding] = [], textures: [(any MTLTexture)?] = [], samplers: [(any MTLSamplerState)?] = []) throws(RenderingError) -> any MTL4ArgumentTable {
        try argumentTable(buffers: buffers.span, textures: textures.span, samplers: samplers.span)
    }

    public mutating func argumentTable(
        buffers: Span<BufferBinding>, textures: Span<(any MTLTexture)?> = Span(), samplers: Span<(any MTLSamplerState)?> = Span()
    ) throws(RenderingError) -> any MTL4ArgumentTable {
        try slot.argumentTables.acquire(residency: &residency, buffers: buffers, textures: textures, samplers: samplers) { texture in tracker.mapPages(of: texture) }
    }

    public mutating func upload(
        _ bytes: RawSpan, bytesPerRow: Int, to target: any MTLTexture, region: MTLRegion? = nil, slice: Int = 0, level: Int = 0, options: MTLBlitOption = []
    ) throws(RenderingError) {
        try RenderingError.require(target.device === commandQueue.device, .sameDevice)
        let place = Transfer.Place(texture: target, level: level, slice: slice)
        let rows = try place.upload(region: region, options: options, bytesPerRow: bytesPerRow, available: bytes.byteCount)
        let staging = try slot.transients.buffer(copying: bytes.extracting(first: rows.length))
        try computePass { scope in
            scope.copy(from: staging, bytesPerRow: rows.bytesPerRow, bytesPerImage: rows.bytesPerImage, to: target, region: rows.region, level: level, slice: slice, options: options)
        }
    }

    // --- [HISTORY]

    public func isPrepared(_ object: AnyObject) -> Bool { submittedHistory[ObjectIdentifier(object)] != nil }
    public mutating func onSubmission(of object: AnyObject, _ run: @escaping @Sendable () -> Void) { submittedHistory[ObjectIdentifier(object)] = (object, run) }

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

    package func shared<Value: Sendable>(_ make: () throws(RenderingError) -> Value) throws(RenderingError) -> Value { try history.value(revision: historyRevision, make) }
    package mutating func onCompletion(_ body: @escaping @Sendable () -> Void) { plans.finished.append(body) }

    // --- [PASSES]

    public mutating func renderPass<Value>(
        descriptor: MTL4RenderPassDescriptor, label: String? = nil, attachmentStages: MTLStages = .fragment, usages: [PassResourceUsage] = [],
        _ body: (inout RenderPassScope) throws(RenderingError) -> Value
    ) throws(RenderingError) -> Value {
        let outputs = try RenderAttachments(descriptor, device: commandQueue.device, stages: attachmentStages, allowsDeferredStores: true)
        return try renderPass(descriptor: descriptor, label: label, outputs: outputs.usages, usages: usages) { scope, _ throws(RenderingError) in try scope.record(outputs, body) }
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
            _ = try graph.order(usages, after: producers, before: .dispatch)
            let value = try encode(graph.commandBuffer, graph.fence)
            graph.tracker.recordFramework(usages)
            return value
        }
    }

    private mutating func order(_ usages: [PassResourceUsage], after producers: MTLStages, before stage: MTLStages) throws(RenderingError) -> BarrierTracker.Accesses {
        let accesses = try admit(usages, stages: stage)
        var barriers = tracker.barriers(for: accesses)
        barriers.include(after: producers, before: stage, visibility: .device)
        try order(barriers) { [fence] encoder in encoder.updateFence(fence, afterEncoderStages: stage) }
        return accesses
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
        try PassResourceUsage.validate(usages, stages: stages, device: commandQueue.device)
        usages.forEach { usage in retain(usage.resource) }
        let accesses = BarrierTracker.Accesses(usages)
        var bridge = BarrierTracker.Barriers()
        bridge.waitForFramework(before: tracker.followsFramework ? .dispatch : [])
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
        case 0... where index < counterHeap.count && counterHeap.type == .timestamp:
            residency.retain(counterHeap)
            commandBuffer.writeTimestamp(counterHeap: counterHeap, index: index)
        default: fail(.unmet(.region))
        }
    }

    public mutating func resolveCounterHeap(_ heap: any MTL4CounterHeap, range: Range<Int>, into buffer: any MTLBuffer, offset: Int = 0) throws(RenderingError) {
        try RenderingError.require(buffer.device === commandQueue.device, .sameDevice)
        try RenderingError.require(heap.type == .timestamp && range.lowerBound >= 0 && range.upperBound <= heap.count && !range.isEmpty, .region)
        let stride = commandQueue.device.size(ofCounterHeapEntry: heap.type)
        try RenderingError.require(stride > 0 && range.count <= Int.max / stride, .region)
        let length = range.count * stride
        let written = try PassResourceUsage(buffer: buffer, offset: offset, length: length, access: .write(stages: .blit), alignment: MemoryLayout<MTL4TimestampHeapEntry>.alignment)
        let address = buffer.gpuAddress + UInt64(offset)
        try recording { graph throws(RenderingError) in
            let accesses = try graph.order([written], after: .all, before: .blit)
            graph.residency.retain(heap)
            let place = MTL4BufferRange(bufferAddress: address, length: UInt64(length))
            graph.commandBuffer.resolveCounterHeap(heap, range: range, buffer: place, fenceToWait: graph.fence, fenceToUpdate: graph.fence)
            graph.tracker.record(accesses)
        }
    }

    mutating func measurePasses(labels: [String]) -> PassMeasurements? {
        measurements = try? PassMeasurements(labels: labels, device: commandQueue.device)
        return measurements
    }

    // --- [SUBMISSION]

    mutating func recording<Value>(_ body: (inout Self) throws(RenderingError) -> Value) throws(RenderingError) -> Value {
        try requireRecording()
        do throws(RenderingError) { return try body(&self) } catch {
            fail(error)
            throw error
        }
    }

    mutating func finish() throws(RenderingError) -> SubmissionRetentions {
        try requireRecording()
        reserved.withLock(\.self).resources.forEach { allocation in retain(allocation) }
        slot.scratch.touched.forEach { buffer in residency.retain(buffer) }
        residency.retain(object: fence)
        let retentions = residency.retentions
        try RenderingError.require(retentions.resources.allSatisfy { allocation in allocation.owningDevice.map { device in device === commandQueue.device } ?? true }, .sameDevice)
        try plans.reserve(in: history)
        return retentions
    }

    private func requireRecording() throws(RenderingError) {
        try failure?.raise()
        try RenderingError.require(historyRevision == history.revision, .cancelled)
    }

    private mutating func fail(_ error: RenderingError) { failure = failure ?? error }
}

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

struct FrameSlot: ~Copyable, Sendable {
    let allocator: any MTL4CommandAllocator
    var scratch: ScratchArena
    var argumentTables: ArgumentTablePool
    var transients: TransientPool

    init(index: Int, configuration: FrameRing.Configuration, pools: TransientLease.Pools) throws(RenderingError) {
        let device = pools.device
        let descriptor = MTL4CommandAllocatorDescriptor()
        descriptor.label = "\(configuration.label).Allocator.\(index)"
        allocator = try RenderingError.bridging(as: { error in .creationFailed(.commandAllocator(index), error) }, { try device.makeCommandAllocator(descriptor: descriptor) })
        scratch = ScratchArena(device: device, configuration: configuration.scratch)
        argumentTables = ArgumentTablePool(device: device, idleFrames: pools.idleFrames)
        transients = TransientPool(from: pools)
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
        argumentTables.discardFrame()
        transients.discardFrame()
    }

    mutating func removeAll() {
        scratch.removeAll()
        argumentTables.removeAll()
        transients.removeAll()
    }
}
