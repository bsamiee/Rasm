internal import Algorithms
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
internal import OrderedCollections
public import QuartzCore
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct SubmissionRetentions: Sendable {
    public var allocations: [any MTLAllocation] = []
    public var resources: [any MTLAllocation] = []
    public var counterHeaps: [any MTL4CounterHeap] = []
    public var argumentTables: [any MTL4ArgumentTable] = []
    public var objects: [any AnyObject & Sendable] = []
}

public struct RecordingResidency: ~Copyable, ~Sendable {
    private var resources: OrderedDictionary<ObjectIdentifier, any MTLAllocation> = [:]
    private var counterHeaps: [ObjectIdentifier: any MTL4CounterHeap] = [:]
    private var argumentTables: [ObjectIdentifier: any MTL4ArgumentTable] = [:]
    private var objects: [ObjectIdentifier: any AnyObject & Sendable] = [:]

    public init() {}

    public var retentions: SubmissionRetentions {
        let retained = resources.values.elements
        return SubmissionRetentions(
            allocations: QueueResidency.roots(of: retained), resources: retained, counterHeaps: Array(counterHeaps.values), argumentTables: Array(argumentTables.values), objects: Array(objects.values)
        )
    }

    public mutating func retain(_ allocation: any MTLAllocation) { resources[ObjectIdentifier(allocation)] = allocation }
    public mutating func retain(_ allocations: some Sequence<any MTLAllocation>) { allocations.forEach { retain($0) } }
    public mutating func retain(_ counterHeap: any MTL4CounterHeap) { counterHeaps[ObjectIdentifier(counterHeap)] = counterHeap }
    public mutating func retain(_ table: any MTL4ArgumentTable) { argumentTables[ObjectIdentifier(table)] = table }
    public mutating func retain(object: any AnyObject & Sendable) { objects[ObjectIdentifier(object)] = object }
}

public final class QueueResidency: Sendable {
    @MemberwiseInit(.public) public struct Configuration: Equatable, Sendable {
        public static let standard = Self()

        public var initialCapacity: Int = 0
        public var memoryLimit: Int? = nil
    }

    private struct AttachedSet {
        struct Owner { weak var object: AnyObject? }

        let residencySet: any MTLResidencySet
        let owner: Owner?
        let layer: Owner?
        let evictable: Bool

        var isExpired: Bool { owner.map { $0.object == nil } == true || layer.map { $0.object == nil } == true }
    }

    private struct State: ~Copyable {
        let persistentSet: any MTLResidencySet
        var owners: [ObjectIdentifier: Set<ObjectIdentifier?>] = [:]
        var requests = 0
        var attachedSets: OrderedDictionary<ObjectIdentifier, AttachedSet> = [:]
        var submitted: [ObjectIdentifier: (set: any MTLResidencySet, roots: [any MTLAllocation])] = [:]
        var emptySets: [any MTLResidencySet] = []
        private var charges: [ObjectIdentifier: (count: Int, bytes: Int)] = [:]
        private(set) var bytes = 0

        mutating func charge(_ roots: some Sequence<any MTLAllocation>) {
            roots.forEach { root in
                let id = ObjectIdentifier(root)
                let held = charges[id] ?? (0, root.allocationBytes)
                charges[id] = (held.count + 1, held.bytes)
                bytes += held.count == 0 ? held.bytes : 0
            }
        }

        mutating func discharge(_ roots: some Sequence<any MTLAllocation>) {
            roots.forEach { root in
                let id = ObjectIdentifier(root)
                let held = charges[id] ?? (1, 0)
                charges[id] = held.count == 1 ? nil : (held.count - 1, held.bytes)
                bytes -= held.count == 1 ? held.bytes : 0
            }
        }
    }

    public static let maximumQueueResidencySets = 32

    private let queue: any MTL4CommandQueue
    private let initialCapacity: Int
    private let memoryLimit: Int
    private let state: Mutex<State>

    public init(queue: any MTL4CommandQueue, configuration: Configuration = .standard) throws(RenderingError) {
        let persistentSet = try queue.device.residencySet(label: "Persistent residency", capacity: configuration.initialCapacity)
        queue.addResidencySet(persistentSet)
        self.queue = queue
        initialCapacity = configuration.initialCapacity
        memoryLimit = configuration.memoryLimit ?? Int(clamping: queue.device.recommendedMaxWorkingSetSize)
        state = Mutex(State(persistentSet: persistentSet))
    }

    deinit { state.withLock { held in queue.removeResidencySets([held.persistentSet] + held.attachedSets.values.map(\.residencySet)) } }

    // --- [SUBMISSIONS]

    public func hold(_ retentions: SubmissionRetentions) throws(RenderingError) -> any MTLResidencySet {
        let allocations = chain(retentions.allocations, retentions.resources)
        try RenderingError.require(allocations.allSatisfy { allocation in allocation.owningDevice.map { device in device === queue.device } ?? true }, .sameDevice)
        var recording = RecordingResidency()
        recording.retain(allocations)
        return try hold(recording.retentions, recycling: false)
    }

    func hold(_ retentions: SubmissionRetentions, recycling: Bool) throws(RenderingError) -> any MTLResidencySet {
        let views = retentions.resources.compactMap { resource -> (any MTLAllocation)? in
            (resource as? any MTLTexture).flatMap { texture in texture.storageMode != .memoryless && (texture.parent != nil || texture.buffer != nil) ? texture : nil }
        }
        return try state.withLock { held throws(RenderingError) in
            held.charge(retentions.allocations)
            let set = try Result { () throws(RenderingError) -> any MTLResidencySet in
                let own = held.bytes <= memoryLimit ? 0 : retentions.allocations.reduce(0) { total, root in total + root.allocationBytes }
                try RenderingError.require(own <= memoryLimit, .capacity(own, limit: memoryLimit))
                try RenderingError.require(held.bytes <= memoryLimit, .workingSet(bytes: held.bytes, limit: memoryLimit))
                return try (recycling ? held.emptySets.popLast() : nil).value { () throws(RenderingError) in
                    try queue.device.residencySet(label: "Submission residency", capacity: max(initialCapacity, retentions.allocations.count + views.count))
                }
            }.mapError { error in
                held.discharge(retentions.allocations)
                return error
            }.get()
            set.addAllocations(retentions.allocations)
            (views.isEmpty ? nil : set)?.addAllocations(views)
            set.commit()
            held.submitted[ObjectIdentifier(set)] = (set, retentions.allocations)
            return set
        }
    }

    public func release(_ submitted: any MTLResidencySet) { release(submitted, recycling: false) }

    func releaseIdleMemory() { extendLifetime(state.withLock { held in exchange(&held.emptySets, with: []) }) }

    func release(_ submitted: any MTLResidencySet, recycling: Bool) {
        state.withLock { held in
            held.submitted.removeValue(forKey: ObjectIdentifier(submitted)).map { active in
                active.set.removeAllAllocations()
                active.set.commit()
                held.discharge(active.roots)
                held.emptySets.append(contentsOf: recycling ? [active.set] : [])
            }
        }
    }

    // --- [PERSISTENT_ALLOCATIONS]

    public var persistentUsage: (allocations: Int, bytes: UInt64) { state.withLock { held in (held.persistentSet.allocationCount, held.persistentSet.allocatedSize) } }

    public func registerPersistent(_ allocations: some Collection<any MTLAllocation>) throws(RenderingError) {
        try RenderingError.require(allocations.allSatisfy { allocation in allocation.owningDevice.map { device in device === queue.device } ?? true }, .sameDevice)
        updatePersistent(adding: allocations)
    }

    public func removePersistent(_ allocations: some Collection<any MTLAllocation>) { updatePersistent(removing: allocations) }

    package func updatePersistent(adding allocations: some Sequence<any MTLAllocation> = [], removing released: some Sequence<any MTLAllocation> = [], owner: ObjectIdentifier? = nil) {
        let incoming = Self.roots(of: allocations)
        let outgoing = Self.roots(of: released)
        let staying: Set<ObjectIdentifier> = outgoing.isEmpty ? [] : Set(incoming.lazy.map(ObjectIdentifier.init))
        state.withLock { held in
            let previous = held.requests
            let added = incoming.filter { allocation in
                let id = ObjectIdentifier(allocation)
                let inserted = held.owners[id, default: []].insert(owner).inserted
                held.requests += inserted && owner != nil ? 1 : 0
                return inserted && held.owners[id]?.count == 1
            }
            let removed = outgoing.filter { allocation in
                let id = ObjectIdentifier(allocation)
                let removed = !staying.contains(id) && held.owners[id]?.remove(owner) != nil
                held.requests -= removed && owner != nil ? 1 : 0
                return removed && held.owners[id]?.isEmpty == true && held.owners.removeValue(forKey: id) != nil
            }
            let changed = added.isEmpty && removed.isEmpty ? nil : held.persistentSet
            changed?.addAllocations(added)
            changed?.removeAllocations(removed)
            held.charge(added)
            held.discharge(removed)
            changed?.commit()
            switch (previous, held.requests) {
            case (0, 1...): held.persistentSet.requestResidency()
            case (1..., 0): held.persistentSet.endResidency()
            default: ()
            }
        }
    }

    package static func roots(of allocations: some Sequence<any MTLAllocation>) -> [any MTLAllocation] { Array(allocations.lazy.flatMap(\.residentAllocations).uniqued(on: ObjectIdentifier.init)) }

    // --- [ATTACHED_SETS]

    public var activeQueueSetCount: Int { state.withLock { held in held.attachedSets.count + 1 } }

    public func attachLayer(_ layer: CAMetalLayer, owner: AnyObject? = nil, evictable: Bool = true) throws(RenderingError) {
        try RenderingError.require(layer.device === queue.device, .sameDevice)
        try attach(AttachedSet(residencySet: layer.residencySet, owner: owner.map { AttachedSet.Owner(object: $0) }, layer: AttachedSet.Owner(object: layer), evictable: evictable))
    }

    public func attachSet(_ residencySet: any MTLResidencySet, owner: AnyObject? = nil, evictable: Bool = true) throws(RenderingError) {
        try attach(AttachedSet(residencySet: residencySet, owner: owner.map { AttachedSet.Owner(object: $0) }, layer: nil, evictable: evictable))
    }

    private func attach(_ attachment: AttachedSet) throws(RenderingError) {
        try RenderingError.require(attachment.residencySet.device === queue.device, .sameDevice)
        let id = ObjectIdentifier(attachment.residencySet)
        let layer = attachment.layer?.object
        try state.withLock { held throws(RenderingError) in
            let obsolete = held.attachedSets.elements.filter { key, entry in key != id && (entry.isExpired || (layer != nil && entry.layer?.object === layer)) }.map(\.key)
            obsolete.forEach { detach($0, in: &held) }
            let isAttached = held.attachedSets.removeValue(forKey: id) != nil
            let isFull = !isAttached && held.attachedSets.count + 1 >= Self.maximumQueueResidencySets
            let oldest = isFull ? held.attachedSets.elements.first { _, entry in entry.evictable } : nil
            try RenderingError.require(!isFull || oldest != nil, .capacity(held.attachedSets.count + 2, limit: Self.maximumQueueResidencySets))
            oldest.map { oldest in detach(oldest.key, in: &held) }
            held.attachedSets[id] = attachment
            (isAttached ? nil : queue)?.addResidencySet(attachment.residencySet)
        }
    }

    public func detachLayer(_ layer: CAMetalLayer) { state.withLock { held in held.attachedSets.elements.first { $0.value.layer?.object === layer }.map { detach($0.key, in: &held) } } }
    public func detachSet(_ residencySet: any MTLResidencySet) { state.withLock { held in detach(ObjectIdentifier(residencySet), in: &held) } }

    private func detach(_ id: ObjectIdentifier, in held: inout State) { held.attachedSets.removeValue(forKey: id).map { entry in queue.removeResidencySet(entry.residencySet) } }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension MTLDevice {
    fileprivate func residencySet(label: String, capacity: Int) throws(RenderingError) -> any MTLResidencySet {
        let descriptor = MTLResidencySetDescriptor()
        (descriptor.label, descriptor.initialCapacity) = (label, max(0, capacity))
        return try RenderingError.bridging(as: { error in .creationFailed(.residencySet, error) }, { try makeResidencySet(descriptor: descriptor) })
    }
}
