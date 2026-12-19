internal import Algorithms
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
    var nativeObjects: [any AnyObject & Sendable] = []

    public init() {}

    package init(allocations: [any MTLAllocation]) { self.allocations = allocations }

    func validateDevice(_ device: any MTLDevice) throws(RenderingError) {
        let resources = chain(allocations, viewResources).lazy.compactMap(\.owningDevice)
        let textureDevices = memorylessTextures.lazy.map(\.device)
        let pipelineDevices = chain(computePipelines.lazy.map(\.device), renderPipelines.lazy.map(\.device))
        let bindingDevices = chain(argumentTables.lazy.map(\.device), samplers.lazy.map(\.device))
        switch chain(chain(resources, textureDevices), chain(pipelineDevices, bindingDevices)).first(where: { $0 !== device }) {
        case .some: throw .init(.unmet(.sameDevice))
        case nil: ()
        }
    }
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
    private var references: OrderedDictionary<ObjectIdentifier, any AnyObject & Sendable> = [:]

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
        result.nativeObjects = references.values.elements
        return result
    }

    public init() {}

    public mutating func retain(_ allocation: any MTLAllocation) {
        let identifier = ObjectIdentifier(allocation)
        switch seenResources.update(with: identifier) {
        case .some: ()
        case nil:
            switch allocation {
            case let texture as any MTLTexture where texture.storageMode == .memoryless: retainMemoryless(texture)
            case let tensor as any MTLTensor:
                switch tensor.buffer {
                case let buffer?: retain(buffer)
                case nil: ()
                }
                tensor.auxiliaryPlanes.lazy.compactMap(\.buffer).forEach { retain($0) }
                allocations[identifier] = tensor
            default:
                let root = storage(of: allocation)
                let resident = (root as? any MTLResource)?.heap ?? root
                let residentIdentifier = ObjectIdentifier(resident)
                switch residentIdentifier {
                case identifier: ()
                default: views[identifier] = allocation
                }
                switch ObjectIdentifier(root) {
                case identifier, residentIdentifier: ()
                case let rootIdentifier: views[rootIdentifier] = root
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

    public consuming func finalize() -> SubmissionRetentions { retentions }

    mutating func retainReference(_ object: any AnyObject & Sendable) { references[ObjectIdentifier(object)] = object }
}

// --- [SERVICES] ------------------------------------------------------------------------

public final class ResidencyLedger: Sendable {
    // --- [CONSTANTS]

    public struct Configuration: Equatable, Sendable {
        public var initialCapacity: Int

        public static let standard = Self()

        public init(initialCapacity: Int = 64) { self.initialCapacity = max(initialCapacity, 0) }
    }

    public static let maximumQueueResidencySets = 32
    private static let internalQueueSetCount = 2

    // --- [STATE]

    private struct AttachedSet {
        struct Owner { weak var object: AnyObject? }

        let residencySet: any MTLResidencySet
        let owner: Owner?
        let layer: Owner?
        let evictable: Bool

        var isExpired: Bool { (owner != nil && owner?.object == nil) || (layer != nil && layer?.object == nil) }
    }

    private struct TransientReference {
        let allocation: any MTLAllocation
        var count = 1
    }

    private struct PersistentReference {
        let allocation: any MTLAllocation
        var owners: Set<ObjectIdentifier?>
    }

    private struct State: ~Copyable {
        let persistentSet: any MTLResidencySet
        let transientSet: any MTLResidencySet
        var persistentAllocations: [ObjectIdentifier: PersistentReference] = [:]
        var transientReferences: [ObjectIdentifier: TransientReference] = [:]
        var pendingRelease: [ObjectIdentifier: any MTLAllocation] = [:]
        var attachedSets: OrderedDictionary<ObjectIdentifier, AttachedSet> = [:]
    }

    private let queue: any MTL4CommandQueue
    private let state: Mutex<State>
    private let pendingReleaseCount = Atomic<Int>(0)

    public convenience init(device: any MTLDevice, queue: any MTL4CommandQueue, configuration: Configuration) throws(RenderingError) {
        try self.init(device: device, queue: queue, initialCapacity: configuration.initialCapacity)
    }

    public init(device: any MTLDevice, queue: any MTL4CommandQueue, initialCapacity: Int = Configuration.standard.initialCapacity) throws(RenderingError) {
        switch ObjectIdentifier(queue.device) {
        case ObjectIdentifier(device): ()
        default: throw .init(.unmet(.sameDevice))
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

    public func attachLayer(_ layer: CAMetalLayer, to queue: any MTL4CommandQueue, owner: AnyObject? = nil, evictable: Bool = true) throws(RenderingError) {
        switch layer.device {
        case let device? where device === queue.device:
            try attach(AttachedSet(residencySet: layer.residencySet, owner: owner.map { AttachedSet.Owner(object: $0) }, layer: AttachedSet.Owner(object: layer), evictable: evictable), to: queue)
        default: throw .init(.unmet(.sameDevice))
        }
    }

    public func attachSet(_ residencySet: any MTLResidencySet, to queue: any MTL4CommandQueue, owner: AnyObject? = nil, evictable: Bool = true) throws(RenderingError) {
        try attach(AttachedSet(residencySet: residencySet, owner: owner.map { AttachedSet.Owner(object: $0) }, layer: nil, evictable: evictable), to: queue)
    }

    private func attach(_ attachment: AttachedSet, to queue: any MTL4CommandQueue) throws(RenderingError) {
        switch (ObjectIdentifier(queue), ObjectIdentifier(attachment.residencySet.device)) {
        case (ObjectIdentifier(self.queue), ObjectIdentifier(queue.device)): ()
        default: throw .init(.unmet(.sameQueue))
        }
        let identifier = ObjectIdentifier(attachment.residencySet)
        let layer = attachment.layer?.object
        try state.withLock { held throws(RenderingError) in
            let obsolete = held.attachedSets.elements.filter { key, entry in key != identifier && (entry.isExpired || (layer != nil && entry.layer?.object === layer)) }
            switch obsolete.count {
            case 0: ()
            default:
                let obsoleteIDs = Set(obsolete.lazy.map(\.key))
                held.attachedSets.removeAll { obsoleteIDs.contains($0.key) }
                queue.removeResidencySets(obsolete.map(\.value.residencySet))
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
                    case nil: throw .init(.unmet(.capacity(Self.internalQueueSetCount + held.attachedSets.count + 1, limit: Self.maximumQueueResidencySets)))
                    }
                default: ()
                }
                held.attachedSets[identifier] = attachment
                queue.addResidencySet(attachment.residencySet)
            }
        }
    }

    public func detachLayer(_ layer: CAMetalLayer, from queue: any MTL4CommandQueue) {
        switch ObjectIdentifier(queue) {
        case ObjectIdentifier(self.queue):
            state.withLock { held in
                let identifier: ObjectIdentifier? =
                    switch held.attachedSets.elements.first(where: { $0.value.layer?.object === layer }) {
                    case let entry?: entry.key
                    case nil: layer.device === queue.device ? ObjectIdentifier(layer.residencySet) : nil
                    }
                switch identifier.flatMap({ held.attachedSets.removeValue(forKey: $0) }) {
                case let removed?: queue.removeResidencySet(removed.residencySet)
                case nil: ()
                }
            }
        default: ()
        }
    }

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

    public func registerPersistent(_ allocations: some Collection<any MTLAllocation>) { updatePersistent(adding: allocations) }

    public func registerPersistent(_ buffers: ArraySlice<any MTLBuffer>) { registerPersistent(buffers.lazy.map { $0 as any MTLAllocation }) }

    public func registerICBPipelines(compute: [any MTLComputePipelineState], render: [any MTLRenderPipelineState]) {
        let computeAllocations = compute.lazy.filter(\.supportIndirectCommandBuffers).map { $0 as any MTLAllocation }
        let renderAllocations = render.lazy.filter(\.supportIndirectCommandBuffers).map { $0 as any MTLAllocation }
        registerPersistent(chain(computeAllocations, renderAllocations))
    }

    public func removePersistent(_ allocations: some Collection<any MTLAllocation>) { updatePersistent(removing: allocations) }

    package func updatePersistent(adding allocations: some Collection<any MTLAllocation> = [], removing released: some Collection<any MTLAllocation> = [], owner: ObjectIdentifier? = nil) {
        switch (allocations.isEmpty, released.isEmpty) {
        case (true, true): ()
        default:
            state.withLock { held in
                let additions = allocations.filter { allocation in
                    let identifier = ObjectIdentifier(allocation)
                    switch (allocation as? any MTLTexture)?.storageMode {
                    case .memoryless: return false
                    default:
                        switch held.persistentAllocations[identifier] {
                        case .some:
                            held.persistentAllocations[identifier]?.owners.insert(owner)
                            return false
                        case nil:
                            held.persistentAllocations[identifier] = PersistentReference(allocation: allocation, owners: [owner])
                            return true
                        }
                    }
                }
                let removals = released.compactMap { allocation -> (any MTLAllocation)? in
                    let identifier = ObjectIdentifier(allocation)
                    held.persistentAllocations[identifier]?.owners.remove(owner)
                    return held.persistentAllocations[identifier]?.owners.isEmpty == true ? held.persistentAllocations.removeValue(forKey: identifier)?.allocation : nil
                }
                let promoted = additions.filter { allocation in
                    let identifier = ObjectIdentifier(allocation)
                    let pending = held.pendingRelease.removeValue(forKey: identifier)
                    return held.transientReferences[identifier] != nil || pending != nil
                }
                let demoted = removals.filter { held.transientReferences[ObjectIdentifier($0)] != nil }
                Self.applyChanges(to: held.transientSet, adding: demoted)
                Self.applyChanges(to: held.persistentSet, adding: additions, removing: removals)
                Self.applyChanges(to: held.transientSet, removing: promoted)
                pendingReleaseCount.store(held.pendingRelease.count, ordering: .releasing)
            }
        }
    }

    package static func roots(of allocations: some Sequence<any MTLAllocation>) -> [any MTLAllocation] {
        let resident = { (allocation: any MTLAllocation) -> any MTLAllocation in
            let root = storage(of: allocation)
            return (root as? any MTLResource)?.heap ?? root
        }
        return Array(
            allocations.lazy.flatMap { allocation -> [any MTLAllocation] in
                switch allocation {
                case let texture as any MTLTexture where texture.storageMode == .memoryless: []
                case let tensor as any MTLTensor: [resident(tensor)] + tensor.auxiliaryPlanes.lazy.compactMap(\.buffer).map(resident)
                default: [resident(allocation)]
                }
            }.uniqued(on: ObjectIdentifier.init))
    }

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
                default: pendingReleaseCount.store(held.pendingRelease.count, ordering: .releasing)
                }
            }
        }
    }

    public func flushPendingTransientReleases() {
        switch pendingReleaseCount.load(ordering: .acquiring) {
        case 0: ()
        default: state.withLock { held in commitTransient(in: &held) }
        }
    }

    private func commitTransient(in held: inout State, adding additions: [any MTLAllocation] = []) {
        let removals = exchange(&held.pendingRelease, with: [:])
        pendingReleaseCount.store(0, ordering: .releasing)
        Self.applyChanges(to: held.transientSet, adding: additions, removing: Array(removals.values))
    }

    package static func applyChanges(to set: any MTLResidencySet, adding additions: [any MTLAllocation] = [], removing removals: [any MTLAllocation] = []) {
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

    private static func makeResidencySet(device: any MTLDevice, label: String, capacity: Int) throws(RenderingError) -> any MTLResidencySet {
        let descriptor = MTLResidencySetDescriptor()
        descriptor.label = label
        descriptor.initialCapacity = max(capacity, 0)
        let mapError: (NSError) -> RenderingError.Reason = { error in .creationFailed(.residencySet, error) }
        return try RenderingError.bridging(as: mapError) { try device.makeResidencySet(descriptor: descriptor) }
    }
}
