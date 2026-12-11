internal import Algorithms
@unsafe @preconcurrency public import Metal
public import QuartzCore
internal import Synchronization

// --- [MODELS] --------------------------------------------------------------------------

public struct SubmissionRetentions: Sendable {
    public var allocations: [any MTLAllocation] = []
    public var argumentTables: [any MTL4ArgumentTable] = []
    public var samplers: [any MTLSamplerState] = []
    public var computePipelines: [any MTLComputePipelineState] = []
    public var renderPipelines: [any MTLRenderPipelineState] = []
    public var memorylessTextures: [any MTLTexture] = []
    var depthStencilStates: [any MTLDepthStencilState] = []
    var rasterizationRateMaps: [any MTLRasterizationRateMap] = []
    var counterHeaps: [any MTL4CounterHeap] = []
    var fences: [any MTLFence] = []

    public init() {}
}

public struct RecordingResidency: ~Copyable, ~Sendable {
    private var seenAllocations: Set<ObjectIdentifier> = []
    private var seenMemoryless: Set<ObjectIdentifier> = []
    private var seenTables: Set<ObjectIdentifier> = []
    private var seenSamplers: Set<ObjectIdentifier> = []
    private var seenComputePipelines: Set<ObjectIdentifier> = []
    private var seenRenderPipelines: Set<ObjectIdentifier> = []
    private var seenReferences: Set<ObjectIdentifier> = []
    public private(set) var retentions = SubmissionRetentions()

    public init() {}

    public mutating func retain(_ allocation: any MTLAllocation) {
        if let texture = allocation as? any MTLTexture, texture.storageMode == .memoryless {
            retainMemoryless(texture)
            return
        }
        let identifier = ObjectIdentifier(allocation)
        if seenAllocations.insert(identifier).inserted {
            retentions.allocations.append(allocation)
        }
    }

    public mutating func retain(_ allocations: [any MTLAllocation]) {
        for allocation in allocations {
            retain(allocation)
        }
    }

    public mutating func retain(table: any MTL4ArgumentTable) {
        if seenTables.insert(ObjectIdentifier(table)).inserted {
            retentions.argumentTables.append(table)
        }
    }

    public mutating func retain(sampler: any MTLSamplerState) {
        if seenSamplers.insert(ObjectIdentifier(sampler)).inserted {
            retentions.samplers.append(sampler)
        }
    }

    public mutating func retain(computePipeline: any MTLComputePipelineState) {
        if seenComputePipelines.insert(ObjectIdentifier(computePipeline)).inserted {
            retentions.computePipelines.append(computePipeline)
        }
    }

    public mutating func retain(renderPipeline: any MTLRenderPipelineState) {
        if seenRenderPipelines.insert(ObjectIdentifier(renderPipeline)).inserted {
            retentions.renderPipelines.append(renderPipeline)
        }
    }

    public mutating func retainMemoryless(_ texture: any MTLTexture) {
        let identifier = ObjectIdentifier(texture)
        if seenMemoryless.insert(identifier).inserted {
            retentions.memorylessTextures.append(texture)
        }
    }

    mutating func retain(depthStencilState: any MTLDepthStencilState) {
        if seenReferences.insert(ObjectIdentifier(depthStencilState)).inserted {
            retentions.depthStencilStates.append(depthStencilState)
        }
    }

    mutating func retain(rasterizationRateMap: any MTLRasterizationRateMap) {
        if seenReferences.insert(ObjectIdentifier(rasterizationRateMap)).inserted {
            retentions.rasterizationRateMaps.append(rasterizationRateMap)
        }
    }

    mutating func retain(counterHeap: any MTL4CounterHeap) {
        if seenReferences.insert(ObjectIdentifier(counterHeap)).inserted {
            retentions.counterHeaps.append(counterHeap)
        }
    }

    mutating func retain(fence: any MTLFence) {
        if seenReferences.insert(ObjectIdentifier(fence)).inserted {
            retentions.fences.append(fence)
        }
    }

    public consuming func finalize() -> SubmissionRetentions {
        retentions
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

public final class ResidencyLedger: Sendable {
    // --- [CONSTANTS]

    public static let maximumQueueResidencySets = 32
    private static let internalQueueSetCount = 2
    private static let releaseBatchSize = 16

    // --- [STATE]

    private struct AttachedSet {
        let residencySet: any MTLResidencySet
        weak var owner: AnyObject?
        let hasOwner: Bool
        let evictable: Bool
        var lastTouchSequence: UInt64
    }

    private struct State: ~Copyable {
        let persistentSet: any MTLResidencySet
        let transientSet: any MTLResidencySet
        var persistentIdentifiers: Set<ObjectIdentifier> = []
        var transientRefCounts: [ObjectIdentifier: (allocation: any MTLAllocation, count: Int)] = [:]
        var pendingRelease: [any MTLAllocation] = []
        var attachedSets: [ObjectIdentifier: AttachedSet] = [:]
        var touchSequence: UInt64 = 0
    }

    private let queue: any MTL4CommandQueue
    private let state: Mutex<State>
    private let hasPendingReleases = Atomic<Bool>(false)

    public init(device: any MTLDevice, queue: any MTL4CommandQueue, initialCapacity: Int = 64) throws(MetalPipelineError) {
        let persistentSet = try Self.makeResidencySet(device: device, label: "MetalPipeline.PersistentResidency", capacity: initialCapacity)
        let transientSet = try Self.makeResidencySet(device: device, label: "MetalPipeline.TransientResidency", capacity: initialCapacity)
        queue.addResidencySets([persistentSet, transientSet])
        self.queue = queue
        self.state = Mutex(State(persistentSet: persistentSet, transientSet: transientSet))
    }

    deinit {
        state.withLock { held in
            queue.removeResidencySets([held.persistentSet, held.transientSet] + held.attachedSets.values.map(\.residencySet))
            held.persistentSet.endResidency()
            held.transientSet.endResidency()
        }
    }

    // --- [RESIDENCY]

    public var activeQueueSetCount: Int {
        state.withLock { held in Self.internalQueueSetCount + held.attachedSets.count }
    }

    public func attachLayer(_ layer: CAMetalLayer, to queue: any MTL4CommandQueue, owner: AnyObject? = nil, evictable: Bool = true) throws(MetalPipelineError) {
        try attachSet(layer.residencySet, to: queue, owner: owner ?? layer, evictable: evictable)
    }

    public func attachSet(
        _ residencySet: any MTLResidencySet,
        to queue: any MTL4CommandQueue,
        owner: AnyObject? = nil,
        evictable: Bool = true,
    ) throws(MetalPipelineError) {
        let identifier = ObjectIdentifier(residencySet)
        try state.withLock { held throws(MetalPipelineError) in
            let staleKeys: [ObjectIdentifier] = held.attachedSets.compactMap { key, entry in
                entry.hasOwner && entry.owner == nil ? key : nil
            }
            let staleSets: [any MTLResidencySet] = staleKeys.compactMap { key in
                held.attachedSets.removeValue(forKey: key)?.residencySet
            }
            if !staleSets.isEmpty {
                queue.removeResidencySets(staleSets)
            }

            held.touchSequence += 1
            if var existing = held.attachedSets[identifier] {
                existing.lastTouchSequence = held.touchSequence
                held.attachedSets[identifier] = existing
                return
            }

            if Self.internalQueueSetCount + held.attachedSets.count >= Self.maximumQueueResidencySets {
                guard
                    let victim =
                        held.attachedSets
                        .filter({ _, entry in entry.evictable })
                        .min(by: { lhs, rhs in lhs.value.lastTouchSequence < rhs.value.lastTouchSequence })
                else {
                    throw MetalPipelineError(
                        subject: "ResidencyLedger",
                        reason: .invalidPassUsage("MTL4CommandQueue residency set limit (\(Self.maximumQueueResidencySets)) exceeded"),
                    )
                }
                if let evicted = held.attachedSets.removeValue(forKey: victim.key) {
                    queue.removeResidencySet(evicted.residencySet)
                }
            }

            held.attachedSets[identifier] = AttachedSet(
                residencySet: residencySet,
                owner: owner,
                hasOwner: owner != nil,
                evictable: evictable,
                lastTouchSequence: held.touchSequence,
            )
            queue.addResidencySet(residencySet)
        }
    }

    public func detachLayer(_ layer: CAMetalLayer, from queue: any MTL4CommandQueue) {
        detachSet(layer.residencySet, from: queue)
    }

    public func detachSet(_ residencySet: any MTLResidencySet, from queue: any MTL4CommandQueue) {
        let identifier = ObjectIdentifier(residencySet)
        state.withLock { held in
            if let removed = held.attachedSets.removeValue(forKey: identifier) {
                queue.removeResidencySet(removed.residencySet)
            }
        }
    }

    public func registerPersistent(_ allocations: some Collection<any MTLAllocation>) {
        guard !allocations.isEmpty else { return }
        state.withLock { held in
            let additions: [any MTLAllocation] = allocations.filter { allocation in
                if let texture = allocation as? any MTLTexture, texture.storageMode == .memoryless {
                    return false
                }
                return held.persistentIdentifiers.insert(ObjectIdentifier(allocation)).inserted
            }
            guard !additions.isEmpty else { return }
            held.persistentSet.addAllocations(additions)
            held.persistentSet.commit()
            held.persistentSet.requestResidency()
        }
    }

    public func registerPersistent(_ buffers: ArraySlice<any MTLBuffer>) {
        registerPersistent(buffers.lazy.map { $0 as any MTLAllocation })
    }

    public func registerICBPipelines(compute: [any MTLComputePipelineState], render: [any MTLRenderPipelineState]) {
        let computeAllocations = compute.lazy.filter(\.supportIndirectCommandBuffers).map { $0 as any MTLAllocation }
        let renderAllocations = render.lazy.filter(\.supportIndirectCommandBuffers).map { $0 as any MTLAllocation }
        registerPersistent(chain(computeAllocations, renderAllocations))
    }

    public func removePersistent(_ allocations: some Collection<any MTLAllocation>) {
        guard !allocations.isEmpty else { return }
        state.withLock { held in
            let removals: [any MTLAllocation] = allocations.compactMap { allocation in
                held.persistentIdentifiers.remove(ObjectIdentifier(allocation)) == nil ? nil : allocation
            }
            guard !removals.isEmpty else { return }
            let transfers = removals.filter { allocation in
                held.transientRefCounts[ObjectIdentifier(allocation)] != nil && !held.transientSet.containsAllocation(allocation)
            }
            if !transfers.isEmpty {
                held.transientSet.addAllocations(transfers)
                held.transientSet.commit()
                held.transientSet.requestResidency()
            }
            held.persistentSet.removeAllocations(removals)
            held.persistentSet.commit()
        }
    }

    func removePersistent(_ buffers: [any MTLBuffer]) {
        removePersistent(buffers.lazy.map { $0 as any MTLAllocation })
    }

    public func acquireTransient(_ allocations: [any MTLAllocation]) {
        guard !allocations.isEmpty || hasPendingReleases.load(ordering: .acquiring) else { return }
        state.withLock { held in
            let additions: [any MTLAllocation] = allocations.compactMap { allocation in
                if let texture = allocation as? any MTLTexture, texture.storageMode == .memoryless {
                    return nil
                }
                let identifier = ObjectIdentifier(allocation)
                if let existing = held.transientRefCounts[identifier] {
                    held.transientRefCounts[identifier] = (existing.allocation, existing.count + 1)
                    return nil
                }
                held.transientRefCounts[identifier] = (allocation, 1)
                return held.persistentIdentifiers.contains(identifier) ? nil : allocation
            }
            if !additions.isEmpty {
                held.transientSet.addAllocations(additions)
            }

            let removals = drainPending(in: &held)
            if !removals.isEmpty {
                held.transientSet.removeAllocations(removals)
            }
            if !additions.isEmpty || !removals.isEmpty {
                held.transientSet.commit()
                if !additions.isEmpty {
                    held.transientSet.requestResidency()
                }
            }
        }
    }

    public func retireTransient(_ allocations: [any MTLAllocation], inFlightCount: Int = 0) {
        guard !allocations.isEmpty || (inFlightCount == 0 && hasPendingReleases.load(ordering: .acquiring)) else { return }
        state.withLock { held in
            held.pendingRelease.append(contentsOf: allocations)
            guard inFlightCount == 0 || held.pendingRelease.count >= Self.releaseBatchSize else {
                hasPendingReleases.store(true, ordering: .releasing)
                return
            }
            flushPending(in: &held)
        }
    }

    public func flushPendingTransientReleases() {
        guard hasPendingReleases.load(ordering: .acquiring) else { return }
        state.withLock { held in
            flushPending(in: &held)
        }
    }

    private func flushPending(in held: inout State) {
        let removals = drainPending(in: &held)
        if !removals.isEmpty {
            held.transientSet.removeAllocations(removals)
            held.transientSet.commit()
        }
    }

    private func drainPending(in held: inout State) -> [any MTLAllocation] {
        guard !held.pendingRelease.isEmpty else { return [] }
        hasPendingReleases.store(false, ordering: .releasing)
        let pending = exchange(&held.pendingRelease, with: [])
        return pending.compactMap { allocation in
            let identifier = ObjectIdentifier(allocation)
            guard let existing = held.transientRefCounts[identifier] else { return nil }
            let remaining = existing.count - 1
            if remaining <= 0 {
                held.transientRefCounts.removeValue(forKey: identifier)
                return held.transientSet.containsAllocation(allocation) ? existing.allocation : nil
            }
            held.transientRefCounts[identifier] = (existing.allocation, remaining)
            return nil
        }
    }

    private static func makeResidencySet(device: any MTLDevice, label: String, capacity: Int) throws(MetalPipelineError) -> any MTLResidencySet {
        let descriptor = MTLResidencySetDescriptor()
        descriptor.label = label
        descriptor.initialCapacity = max(capacity, 1)
        let residencySet = try mapMetalError(subject: label, { error in .resourceCreationFailed("MTLResidencySet: \(error.localizedDescription)") }) {
            try device.makeResidencySet(descriptor: descriptor)
        }
        residencySet.commit()
        residencySet.requestResidency()
        return residencySet
    }
}
