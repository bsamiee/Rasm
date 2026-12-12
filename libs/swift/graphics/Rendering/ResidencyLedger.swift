internal import Algorithms
public import Encoding
@unsafe @preconcurrency public import Metal
internal import OrderedCollections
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
    var counterHeaps: [any MTL4CounterHeap] = []
    var viewResources: [any MTLAllocation] = []
    var nativeObjects: [any Sendable] = []

    public init() {}
}

public struct RecordingResidency: ~Copyable, ~Sendable {
    private var seenResources: Set<ObjectIdentifier> = []
    private var seenMemoryless: Set<ObjectIdentifier> = []
    private var seenTables: Set<ObjectIdentifier> = []
    private var seenSamplers: Set<ObjectIdentifier> = []
    private var seenComputePipelines: Set<ObjectIdentifier> = []
    private var seenRenderPipelines: Set<ObjectIdentifier> = []
    private var seenReferences: Set<ObjectIdentifier> = []
    public private(set) var retentions = SubmissionRetentions()

    public init() {}

    public mutating func retain(_ allocation: any MTLAllocation) {
        switch allocation as? any MTLTexture {
        case let texture? where texture.storageMode == .memoryless: retainMemoryless(texture)
        default:
            guard seenResources.insert(ObjectIdentifier(allocation)).inserted else { return }
            (allocation as? any MTLTensor)?.auxiliaryPlanes.lazy.compactMap(\.buffer).forEach { retain($0) }
            let root = storage(of: allocation)
            let resident = (root as? any MTLResource)?.heap ?? root
            if allocation === resident {
                retentions.allocations.append(resident)
            } else {
                retentions.viewResources.append(allocation)
                if seenResources.insert(ObjectIdentifier(resident)).inserted { retentions.allocations.append(resident) }
            }
        }
    }

    public mutating func retain(_ allocations: [any MTLAllocation]) { allocations.forEach { retain($0) } }

    public mutating func retain(table: any MTL4ArgumentTable) { if seenTables.insert(ObjectIdentifier(table)).inserted { retentions.argumentTables.append(table) } }

    public mutating func retain(sampler: any MTLSamplerState) { if seenSamplers.insert(ObjectIdentifier(sampler)).inserted { retentions.samplers.append(sampler) } }

    public mutating func retain(computePipeline: any MTLComputePipelineState) {
        if seenComputePipelines.insert(ObjectIdentifier(computePipeline)).inserted { retentions.computePipelines.append(computePipeline) }
    }

    public mutating func retain(renderPipeline: any MTLRenderPipelineState) {
        if seenRenderPipelines.insert(ObjectIdentifier(renderPipeline)).inserted { retentions.renderPipelines.append(renderPipeline) }
    }

    public mutating func retainMemoryless(_ texture: any MTLTexture) {
        let identifier = ObjectIdentifier(texture)
        if seenMemoryless.insert(identifier).inserted { retentions.memorylessTextures.append(texture) }
    }

    mutating func retain(depthStencilState: any MTLDepthStencilState) { retainReference(depthStencilState) }
    mutating func retain(rasterizationRateMap: any MTLRasterizationRateMap) { retainReference(rasterizationRateMap) }
    mutating func retain(counterHeap: any MTL4CounterHeap) { if seenReferences.insert(ObjectIdentifier(counterHeap)).inserted { retentions.counterHeaps.append(counterHeap) } }
    mutating func retain(fence: any MTLFence) { retainReference(fence) }

    mutating func retainNative(_ objects: [any Sendable]) { retentions.nativeObjects.append(contentsOf: objects) }

    public consuming func finalize() -> SubmissionRetentions { retentions }

    private mutating func retainReference(_ object: any AnyObject & Sendable) { if seenReferences.insert(ObjectIdentifier(object)).inserted { retentions.nativeObjects.append(object) } }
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

        var isExpired: Bool { hasOwner && owner == nil }
    }

    private struct TransientReference {
        let allocation: any MTLAllocation
        var count: Int
        var isInTransientSet: Bool
    }

    private struct State: ~Copyable {
        let persistentSet: any MTLResidencySet
        let transientSet: any MTLResidencySet
        var persistentIdentifiers: Set<ObjectIdentifier> = []
        var transientReferences: [ObjectIdentifier: TransientReference] = [:]
        var pendingRelease: [any MTLAllocation] = []
        var attachedSets: OrderedDictionary<ObjectIdentifier, AttachedSet> = [:]
    }

    private let queue: any MTL4CommandQueue
    private let state: Mutex<State>
    private let hasPendingReleases = Atomic<Bool>(false)

    public init(device: any MTLDevice, queue: any MTL4CommandQueue, initialCapacity: Int = 64) throws(DomainError<MetalPipelineReason>) {
        guard device === queue.device else { throw .init(subject: "ResidencyLedger", reason: .invalidPassUsage("The residency ledger and command queue require the same Metal device")) }
        let persistentSet = try Self.makeResidencySet(device: device, label: "MetalPipeline.PersistentResidency", capacity: initialCapacity)
        let transientSet = try Self.makeResidencySet(device: device, label: "MetalPipeline.TransientResidency", capacity: initialCapacity)
        queue.addResidencySets([persistentSet, transientSet])
        persistentSet.commit()
        transientSet.commit()
        persistentSet.requestResidency()
        transientSet.requestResidency()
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

    public var activeQueueSetCount: Int { state.withLock { held in Self.internalQueueSetCount + held.attachedSets.count } }

    public func attachLayer(_ layer: CAMetalLayer, to queue: any MTL4CommandQueue, owner: AnyObject? = nil, evictable: Bool = true) throws(DomainError<MetalPipelineReason>) {
        try attachSet(layer.residencySet, to: queue, owner: owner ?? layer, evictable: evictable)
    }

    public func attachSet(_ residencySet: any MTLResidencySet, to queue: any MTL4CommandQueue, owner: AnyObject? = nil, evictable: Bool = true) throws(DomainError<MetalPipelineReason>) {
        guard queue === self.queue, residencySet.device === queue.device else {
            throw .init(subject: "ResidencyLedger", reason: .invalidPassUsage("The residency set requires this ledger’s command queue and Metal device"))
        }
        let identifier = ObjectIdentifier(residencySet)
        try state.withLock { held throws(DomainError<MetalPipelineReason>) in
            let staleKeys = held.attachedSets.compactMap { key, entry in entry.isExpired ? key : nil }
            let staleSets: [any MTLResidencySet] = staleKeys.compactMap { key in held.attachedSets.removeValue(forKey: key)?.residencySet }
            if !staleSets.isEmpty { queue.removeResidencySets(staleSets) }

            switch held.attachedSets.index(forKey: identifier) {
            case let index?: held.attachedSets.moveSubrange(index...index, to: held.attachedSets.count)
            case nil:
                switch Self.maximumQueueResidencySets - Self.internalQueueSetCount - held.attachedSets.count {
                case ...0:
                    switch held.attachedSets.elements.firstIndex(where: { $0.value.evictable }) {
                    case let victim?: queue.removeResidencySet(held.attachedSets.remove(at: victim).value.residencySet)
                    case nil: throw .init(subject: "ResidencyLedger", reason: .invalidPassUsage("MTL4CommandQueue residency set limit (\(Self.maximumQueueResidencySets)) exceeded"))
                    }
                default: break
                }
                held.attachedSets[identifier] = AttachedSet(residencySet: residencySet, owner: owner, hasOwner: owner != nil, evictable: evictable)
                queue.addResidencySet(residencySet)
            }
        }
    }

    public func detachLayer(_ layer: CAMetalLayer, from queue: any MTL4CommandQueue) { detachSet(layer.residencySet, from: queue) }

    public func detachSet(_ residencySet: any MTLResidencySet, from queue: any MTL4CommandQueue) {
        guard queue === self.queue else { return }
        let identifier = ObjectIdentifier(residencySet)
        state.withLock { held in
            switch held.attachedSets.removeValue(forKey: identifier) {
            case let removed?: queue.removeResidencySet(removed.residencySet)
            case nil: break
            }
        }
    }

    public func registerPersistent(_ allocations: some Collection<any MTLAllocation>) {
        guard !allocations.isEmpty else { return }
        state.withLock { held in
            let additions: [any MTLAllocation] = allocations.filter { allocation in
                (allocation as? any MTLTexture)?.storageMode != .memoryless && held.persistentIdentifiers.insert(ObjectIdentifier(allocation)).inserted
            }
            guard !additions.isEmpty else { return }
            held.persistentSet.addAllocations(additions)
            held.persistentSet.commit()
        }
    }

    public func registerPersistent(_ buffers: ArraySlice<any MTLBuffer>) { registerPersistent(buffers.lazy.map { $0 as any MTLAllocation }) }

    public func registerICBPipelines(compute: [any MTLComputePipelineState], render: [any MTLRenderPipelineState]) {
        let computeAllocations = compute.lazy.filter(\.supportIndirectCommandBuffers).map { $0 as any MTLAllocation }
        let renderAllocations = render.lazy.filter(\.supportIndirectCommandBuffers).map { $0 as any MTLAllocation }
        registerPersistent(chain(computeAllocations, renderAllocations))
    }

    public func removePersistent(_ allocations: some Collection<any MTLAllocation>) {
        guard !allocations.isEmpty else { return }
        state.withLock { held in
            let removals: [any MTLAllocation] = allocations.compactMap { allocation in held.persistentIdentifiers.remove(ObjectIdentifier(allocation)) == nil ? nil : allocation }
            guard !removals.isEmpty else { return }
            let transfers = removals.filter { allocation in
                let identifier = ObjectIdentifier(allocation)
                switch held.transientReferences[identifier] {
                case let reference? where !reference.isInTransientSet:
                    held.transientReferences[identifier]?.isInTransientSet = true
                    return true
                default: return false
                }
            }
            if !transfers.isEmpty {
                held.transientSet.addAllocations(transfers)
                held.transientSet.commit()
            }
            held.persistentSet.removeAllocations(removals)
            held.persistentSet.commit()
        }
    }

    func removePersistent(_ buffers: [any MTLBuffer]) { removePersistent(buffers.lazy.map { $0 as any MTLAllocation }) }

    public func acquireTransient(_ allocations: [any MTLAllocation]) {
        guard !allocations.isEmpty || hasPendingReleases.load(ordering: .acquiring) else { return }
        state.withLock { held in
            let additions: [any MTLAllocation] = allocations.compactMap { allocation in
                guard (allocation as? any MTLTexture)?.storageMode != .memoryless else { return nil }
                let identifier = ObjectIdentifier(allocation)
                switch held.transientReferences[identifier]?.count {
                case let count?:
                    held.transientReferences[identifier]?.count = count + 1
                    return nil
                case nil:
                    let needsResidency = !held.persistentIdentifiers.contains(identifier)
                    held.transientReferences[identifier] = TransientReference(allocation: allocation, count: 1, isInTransientSet: needsResidency)
                    return needsResidency ? allocation : nil
                }
            }
            commitTransient(in: &held, adding: additions)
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
            commitTransient(in: &held)
        }
    }

    public func flushPendingTransientReleases() {
        guard hasPendingReleases.load(ordering: .acquiring) else { return }
        state.withLock { held in commitTransient(in: &held) }
    }

    private func commitTransient(in held: inout State, adding additions: [any MTLAllocation] = []) {
        let removals = drainPending(in: &held)
        if !additions.isEmpty { held.transientSet.addAllocations(additions) }
        if !removals.isEmpty { held.transientSet.removeAllocations(removals) }
        if !additions.isEmpty || !removals.isEmpty { held.transientSet.commit() }
    }

    private func drainPending(in held: inout State) -> [any MTLAllocation] {
        guard !held.pendingRelease.isEmpty else { return [] }
        hasPendingReleases.store(false, ordering: .releasing)
        let pending = exchange(&held.pendingRelease, with: [])
        return pending.compactMap { allocation in
            let identifier = ObjectIdentifier(allocation)
            switch held.transientReferences[identifier]?.count {
            case .some(1): return held.transientReferences.removeValue(forKey: identifier).flatMap { $0.isInTransientSet ? $0.allocation : nil }
            case let count?:
                held.transientReferences[identifier]?.count = count - 1
                return nil
            case nil: return nil
            }
        }
    }

    private static func makeResidencySet(device: any MTLDevice, label: String, capacity: Int) throws(DomainError<MetalPipelineReason>) -> any MTLResidencySet {
        let descriptor = MTLResidencySetDescriptor()
        descriptor.label = label
        descriptor.initialCapacity = max(capacity, 1)
        return try DomainError<MetalPipelineReason>.catching(subject: label, as: { (error: any Error) in .resourceCreationFailed("MTLResidencySet: \(error.localizedDescription)") }) {
            try device.makeResidencySet(descriptor: descriptor)
        }
    }
}
