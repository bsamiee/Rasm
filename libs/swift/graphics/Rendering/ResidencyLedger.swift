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
    private var allocations: OrderedDictionary<ObjectIdentifier, any MTLAllocation> = [:]
    private var views: OrderedDictionary<ObjectIdentifier, any MTLAllocation> = [:]
    private var memoryless: OrderedDictionary<ObjectIdentifier, any MTLTexture> = [:]
    private var tables: OrderedDictionary<ObjectIdentifier, any MTL4ArgumentTable> = [:]
    private var samplers: OrderedDictionary<ObjectIdentifier, any MTLSamplerState> = [:]
    private var computePipelines: OrderedDictionary<ObjectIdentifier, any MTLComputePipelineState> = [:]
    private var renderPipelines: OrderedDictionary<ObjectIdentifier, any MTLRenderPipelineState> = [:]
    private var counterHeaps: OrderedDictionary<ObjectIdentifier, any MTL4CounterHeap> = [:]
    private var references: OrderedDictionary<ObjectIdentifier, any Sendable> = [:]
    private var nativeObjects: [any Sendable] = []

    public var retentions: SubmissionRetentions {
        var result = SubmissionRetentions()
        let indirectCompute = computePipelines.values.lazy.filter(\.supportIndirectCommandBuffers).map { $0 as any MTLAllocation }
        let indirectRender = renderPipelines.values.lazy.filter(\.supportIndirectCommandBuffers).map { $0 as any MTLAllocation }
        let indirectPipelines = chain(indirectCompute, indirectRender).filter { allocations[ObjectIdentifier($0)] == nil }
        result.allocations = indirectPipelines.isEmpty ? allocations.values.elements : allocations.values.elements + indirectPipelines
        result.viewResources = views.values.elements
        result.memorylessTextures = memoryless.values.elements
        result.argumentTables = tables.values.elements
        result.samplers = samplers.values.elements
        result.computePipelines = computePipelines.values.elements
        result.renderPipelines = renderPipelines.values.elements
        result.counterHeaps = counterHeaps.values.elements
        result.nativeObjects = references.values.elements + nativeObjects
        return result
    }

    public init() {}

    public mutating func retain(_ allocation: any MTLAllocation) {
        let identifier = ObjectIdentifier(allocation)
        switch seenResources.update(with: identifier) {
        case .some: ()
        case nil:
            switch allocation as? any MTLTexture {
            case let texture? where texture.storageMode == .memoryless: retainMemoryless(texture)
            default:
                (allocation as? any MTLTensor)?.auxiliaryPlanes.lazy.compactMap(\.buffer).forEach { retain($0) }
                let root = storage(of: allocation)
                let resident = (root as? any MTLResource)?.heap ?? root
                let residentIdentifier = ObjectIdentifier(resident)
                switch residentIdentifier {
                case identifier: ()
                default: views[identifier] = allocation
                }
                allocations[residentIdentifier] = resident
            }
        }
    }

    public mutating func retain(_ allocations: [any MTLAllocation]) { allocations.forEach { retain($0) } }

    public mutating func retain(table: any MTL4ArgumentTable) { tables[ObjectIdentifier(table)] = table }

    public mutating func retain(sampler: any MTLSamplerState) { samplers[ObjectIdentifier(sampler)] = sampler }

    public mutating func retain(computePipeline: any MTLComputePipelineState) { computePipelines[ObjectIdentifier(computePipeline)] = computePipeline }

    public mutating func retain(renderPipeline: any MTLRenderPipelineState) { renderPipelines[ObjectIdentifier(renderPipeline)] = renderPipeline }

    public mutating func retainMemoryless(_ texture: any MTLTexture) { memoryless[ObjectIdentifier(texture)] = texture }

    mutating func retain(depthStencilState: any MTLDepthStencilState) { retainReference(depthStencilState) }
    mutating func retain(rasterizationRateMap: any MTLRasterizationRateMap) { retainReference(rasterizationRateMap) }
    mutating func retain(counterHeap: any MTL4CounterHeap) { counterHeaps[ObjectIdentifier(counterHeap)] = counterHeap }
    mutating func retain(fence: any MTLFence) { retainReference(fence) }

    mutating func retainNative(_ objects: [any Sendable]) {
        objects.forEach { object in
            switch object {
            case let effect as NativeMetalFXEffect: references[effect.identity] = effect
            case let reference as any AnyObject & Sendable where type(of: object) is AnyClass: retainReference(reference)
            default: nativeObjects.append(object)
            }
        }
    }

    public consuming func finalize() -> SubmissionRetentions { retentions }

    private mutating func retainReference(_ object: any AnyObject & Sendable) { references[ObjectIdentifier(object)] = object }
}

// --- [SERVICES] ------------------------------------------------------------------------

public final class ResidencyLedger: Sendable {
    // --- [CONSTANTS]

    public static let maximumQueueResidencySets = 32
    private static let internalQueueSetCount = 2

    // --- [STATE]

    private struct AttachedSet {
        struct Owner { weak var object: AnyObject? }

        let residencySet: any MTLResidencySet
        let owner: Owner?
        let evictable: Bool

        var isExpired: Bool { owner != nil && owner?.object == nil }
    }

    private struct TransientReference {
        let allocation: any MTLAllocation
        var count = 1
    }

    private struct State: ~Copyable {
        let persistentSet: any MTLResidencySet
        let transientSet: any MTLResidencySet
        var persistentAllocations: [ObjectIdentifier: any MTLAllocation] = [:]
        var transientReferences: [ObjectIdentifier: TransientReference] = [:]
        var pendingRelease: [ObjectIdentifier: any MTLAllocation] = [:]
        var attachedSets: OrderedDictionary<ObjectIdentifier, AttachedSet> = [:]
    }

    private let queue: any MTL4CommandQueue
    private let state: Mutex<State>
    private let hasPendingReleases = Atomic<Bool>(false)

    public init(device: any MTLDevice, queue: any MTL4CommandQueue, initialCapacity: Int = 64) throws(DomainError<MetalPipelineReason>) {
        switch ObjectIdentifier(queue.device) {
        case ObjectIdentifier(device): ()
        default: throw .init(subject: "ResidencyLedger", reason: .invalidPassUsage("The residency ledger and command queue require the same Metal device"))
        }
        let persistentSet = try Self.makeResidencySet(device: device, label: "MetalPipeline.PersistentResidency", capacity: initialCapacity)
        let transientSet = try Self.makeResidencySet(device: device, label: "MetalPipeline.TransientResidency", capacity: initialCapacity)
        queue.addResidencySets([persistentSet, transientSet])
        self.queue = queue
        self.state = Mutex(State(persistentSet: persistentSet, transientSet: transientSet))
    }

    deinit { state.withLock { held in queue.removeResidencySets([held.persistentSet, held.transientSet] + held.attachedSets.values.map(\.residencySet)) } }

    // --- [RESIDENCY]

    public var activeQueueSetCount: Int { state.withLock { held in Self.internalQueueSetCount + held.attachedSets.count } }

    public func attachLayer(_ layer: CAMetalLayer, to queue: any MTL4CommandQueue, owner: AnyObject? = nil, evictable: Bool = true) throws(DomainError<MetalPipelineReason>) {
        try attachSet(layer.residencySet, to: queue, owner: owner ?? layer, evictable: evictable)
    }

    public func attachSet(_ residencySet: any MTLResidencySet, to queue: any MTL4CommandQueue, owner: AnyObject? = nil, evictable: Bool = true) throws(DomainError<MetalPipelineReason>) {
        switch (ObjectIdentifier(queue), ObjectIdentifier(residencySet.device)) {
        case (ObjectIdentifier(self.queue), ObjectIdentifier(queue.device)): ()
        default: throw .init(subject: "ResidencyLedger", reason: .invalidPassUsage("The residency set requires this ledger’s command queue and Metal device"))
        }
        let identifier = ObjectIdentifier(residencySet)
        let attachment = AttachedSet(residencySet: residencySet, owner: owner.map { AttachedSet.Owner(object: $0) }, evictable: evictable)
        try state.withLock { held throws(DomainError<MetalPipelineReason>) in
            let expired = held.attachedSets.elements.filter { key, entry in key != identifier && entry.isExpired }
            switch expired.count {
            case 0: ()
            default:
                let expiredIDs = Set(expired.lazy.map(\.key))
                held.attachedSets.removeAll { expiredIDs.contains($0.key) }
                queue.removeResidencySets(expired.map(\.value.residencySet))
            }

            switch held.attachedSets.index(forKey: identifier) {
            case let index?:
                held.attachedSets.values[index] = attachment
                held.attachedSets.moveSubrange(index...index, to: held.attachedSets.count)
            case nil:
                switch Self.maximumQueueResidencySets - Self.internalQueueSetCount - held.attachedSets.count {
                case ...0:
                    switch held.attachedSets.elements.firstIndex(where: { $0.value.evictable }) {
                    case let victim?: queue.removeResidencySet(held.attachedSets.remove(at: victim).value.residencySet)
                    case nil: throw .init(subject: "ResidencyLedger", reason: .invalidPassUsage("MTL4CommandQueue residency set limit (\(Self.maximumQueueResidencySets)) exceeded"))
                    }
                default: break
                }
                held.attachedSets[identifier] = attachment
                queue.addResidencySet(residencySet)
            }
        }
    }

    public func detachLayer(_ layer: CAMetalLayer, from queue: any MTL4CommandQueue) { detachSet(layer.residencySet, from: queue) }

    public func detachSet(_ residencySet: any MTLResidencySet, from queue: any MTL4CommandQueue) {
        switch ObjectIdentifier(queue) {
        case ObjectIdentifier(self.queue):
            state.withLock { held in
                switch held.attachedSets.removeValue(forKey: ObjectIdentifier(residencySet)) {
                case let removed?: queue.removeResidencySet(removed.residencySet)
                case nil: ()
                }
            }
        default: ()
        }
    }

    public func registerPersistent(_ allocations: some Collection<any MTLAllocation>) {
        if !allocations.isEmpty {
            state.withLock { held in
                let additions = allocations.filter { allocation in
                    (allocation as? any MTLTexture)?.storageMode != .memoryless && held.persistentAllocations.updateValue(allocation, forKey: ObjectIdentifier(allocation)) == nil
                }
                Self.applyChanges(to: held.persistentSet, adding: additions)
                let transfers = additions.filter { allocation in
                    let identifier = ObjectIdentifier(allocation)
                    return held.transientReferences[identifier] != nil || held.pendingRelease.removeValue(forKey: identifier) != nil
                }
                Self.applyChanges(to: held.transientSet, removing: transfers)
                hasPendingReleases.store(!held.pendingRelease.isEmpty, ordering: .releasing)
            }
        }
    }

    public func registerPersistent(_ buffers: ArraySlice<any MTLBuffer>) { registerPersistent(buffers.lazy.map { $0 as any MTLAllocation }) }

    public func registerICBPipelines(compute: [any MTLComputePipelineState], render: [any MTLRenderPipelineState]) {
        let computeAllocations = compute.lazy.filter(\.supportIndirectCommandBuffers).map { $0 as any MTLAllocation }
        let renderAllocations = render.lazy.filter(\.supportIndirectCommandBuffers).map { $0 as any MTLAllocation }
        registerPersistent(chain(computeAllocations, renderAllocations))
    }

    public func removePersistent(_ allocations: some Collection<any MTLAllocation>) {
        if !allocations.isEmpty {
            state.withLock { held in
                let removals: [any MTLAllocation] = allocations.compactMap { held.persistentAllocations.removeValue(forKey: ObjectIdentifier($0)) }
                let transfers = removals.filter { held.transientReferences[ObjectIdentifier($0)] != nil }
                Self.applyChanges(to: held.transientSet, adding: transfers)
                Self.applyChanges(to: held.persistentSet, removing: removals)
            }
        }
    }

    func removePersistent(_ buffers: [any MTLBuffer]) { removePersistent(buffers.lazy.map { $0 as any MTLAllocation }) }

    public func acquireTransient(_ allocations: [any MTLAllocation]) {
        switch allocations.count {
        case 0: flushPendingTransientReleases()
        default:
            state.withLock { held in
                let additions: [any MTLAllocation] = allocations.compactMap { allocation in
                    switch (allocation as? any MTLTexture)?.storageMode {
                    case .memoryless: return nil
                    default:
                        let identifier = ObjectIdentifier(allocation)
                        switch held.transientReferences[identifier] {
                        case .some:
                            held.transientReferences[identifier]?.count += 1
                            return nil
                        case nil:
                            held.transientReferences[identifier] = TransientReference(allocation: allocation)
                            let alreadyResident = held.pendingRelease.removeValue(forKey: identifier) != nil || held.persistentAllocations[identifier] != nil
                            return alreadyResident ? nil : allocation
                        }
                    }
                }
                commitTransient(in: &held, adding: additions)
            }
        }
    }

    public func retireTransient(_ allocations: [any MTLAllocation], inFlightCount: Int = 0) {
        switch (allocations.count, inFlightCount) {
        case (0, ...0): flushPendingTransientReleases()
        case (0, _): ()
        default:
            state.withLock { held in
                allocations.forEach { allocation in
                    let identifier = ObjectIdentifier(allocation)
                    switch held.transientReferences[identifier]?.count {
                    case .some(1):
                        let reference = held.transientReferences.removeValue(forKey: identifier)
                        held.pendingRelease[identifier] = held.persistentAllocations[identifier] == nil ? reference?.allocation : nil
                    case .some: held.transientReferences[identifier]?.count -= 1
                    case nil: ()
                    }
                }
                switch inFlightCount {
                case ...0: commitTransient(in: &held)
                default: hasPendingReleases.store(!held.pendingRelease.isEmpty, ordering: .releasing)
                }
            }
        }
    }

    public func flushPendingTransientReleases() { if hasPendingReleases.load(ordering: .acquiring) { state.withLock { held in commitTransient(in: &held) } } }

    private func commitTransient(in held: inout State, adding additions: [any MTLAllocation] = []) {
        let removals = exchange(&held.pendingRelease, with: [:])
        hasPendingReleases.store(false, ordering: .releasing)
        Self.applyChanges(to: held.transientSet, adding: additions, removing: Array(removals.values))
    }

    private static func applyChanges(to set: any MTLResidencySet, adding additions: [any MTLAllocation] = [], removing removals: [any MTLAllocation] = []) {
        switch additions.count {
        case 0: ()
        default: set.addAllocations(additions)
        }
        switch removals.count {
        case 0: ()
        default: set.removeAllocations(removals)
        }
        switch (additions.count, removals.count) {
        case (0, 0): ()
        default: set.commit()
        }
    }

    private static func makeResidencySet(device: any MTLDevice, label: String, capacity: Int) throws(DomainError<MetalPipelineReason>) -> any MTLResidencySet {
        let descriptor = MTLResidencySetDescriptor()
        descriptor.label = label
        descriptor.initialCapacity = max(capacity, 0)
        return try DomainError<MetalPipelineReason>.catching(subject: label, as: { (error: any Error) in .resourceCreationFailed("MTLResidencySet: \(error.localizedDescription)") }) {
            try device.makeResidencySet(descriptor: descriptor)
        }
    }
}
