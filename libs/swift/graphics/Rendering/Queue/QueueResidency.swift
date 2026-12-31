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
    private var allocations: OrderedDictionary<ObjectIdentifier, any MTLAllocation> = [:]
    private var resources: [ObjectIdentifier: any MTLAllocation] = [:]
    private var counterHeaps: [ObjectIdentifier: any MTL4CounterHeap] = [:]
    private var argumentTables: [ObjectIdentifier: any MTL4ArgumentTable] = [:]
    private var objects: [ObjectIdentifier: any AnyObject & Sendable] = [:]

    public init() {}

    public var retentions: SubmissionRetentions {
        SubmissionRetentions(
            allocations: allocations.values.elements, resources: Array(resources.values), counterHeaps: Array(counterHeaps.values), argumentTables: Array(argumentTables.values),
            objects: Array(objects.values))
    }

    public mutating func retain(_ allocation: any MTLAllocation) {
        switch resources.updateValue(allocation, forKey: ObjectIdentifier(allocation)) {
        case .some: ()
        case nil: allocation.residentAllocations.forEach { resident in allocations[ObjectIdentifier(resident)] = resident }
        }
    }

    public mutating func retain(_ allocations: some Sequence<any MTLAllocation>) { allocations.forEach { retain($0) } }
    public mutating func retain(_ counterHeap: any MTL4CounterHeap) { counterHeaps[ObjectIdentifier(counterHeap)] = counterHeap }
    public mutating func retain(_ table: any MTL4ArgumentTable) { argumentTables[ObjectIdentifier(table)] = table }
    public mutating func retain(object: any AnyObject & Sendable) { objects[ObjectIdentifier(object)] = object }
}

public final class QueueResidency: Sendable {
    public struct Configuration: Equatable, Sendable {
        public static let standard = Self()

        public var initialCapacity: Int
        public var memoryLimit: Int?

        public init(initialCapacity: Int = 64, memoryLimit: Int? = nil) {
            self.initialCapacity = max(initialCapacity, 0)
            self.memoryLimit = memoryLimit
        }
    }

    private struct AttachedSet {
        struct Owner { weak var object: AnyObject? }

        let residencySet: any MTLResidencySet
        let owner: Owner?
        let layer: Owner?
        let evictable: Bool

        var isExpired: Bool { (owner != nil && owner?.object == nil) || (layer != nil && layer?.object == nil) }
    }

    private struct State: ~Copyable {
        let persistentSet: any MTLResidencySet
        var owners: [ObjectIdentifier: Set<ObjectIdentifier?>] = [:]
        var requesters: Set<ObjectIdentifier> = []
        var attachedSets: OrderedDictionary<ObjectIdentifier, AttachedSet> = [:]
        var submitted: [ObjectIdentifier: (set: any MTLResidencySet, roots: [any MTLAllocation])] = [:]
        var emptySets: [any MTLResidencySet] = []
        private var charges: [ObjectIdentifier: (count: Int, bytes: Int)] = [:]
        private(set) var bytes = 0

        func size(with roots: [any MTLAllocation]) -> Int { roots.reduce(bytes) { total, root in total + (charges[ObjectIdentifier(root)] == nil ? root.allocationBytes : 0) } }

        mutating func charge(_ roots: some Sequence<any MTLAllocation>) {
            roots.forEach { root in
                let held = charges[ObjectIdentifier(root)] ?? (0, root.allocationBytes)
                charges[ObjectIdentifier(root)] = (held.count + 1, held.bytes)
                bytes += held.count == 0 ? held.bytes : 0
            }
        }

        mutating func discharge(_ roots: some Sequence<any MTLAllocation>) {
            roots.forEach { root in
                let held = charges[ObjectIdentifier(root)] ?? (1, 0)
                charges[ObjectIdentifier(root)] = held.count == 1 ? nil : (held.count - 1, held.bytes)
                bytes -= held.count == 1 ? held.bytes : 0
            }
        }
    }

    public static let maximumQueueResidencySets = 32

    private let queue: any MTL4CommandQueue
    private let configuration: Configuration
    private let memoryLimit: Int
    private let state: Mutex<State>

    public init(device: any MTLDevice, queue: any MTL4CommandQueue, configuration: Configuration = .standard) throws(RenderingError) {
        try RenderingError.require(queue.device === device, .sameDevice)
        let persistentSet = try device.residencySet(label: "Persistent residency", capacity: configuration.initialCapacity)
        queue.addResidencySet(persistentSet)
        self.queue = queue
        self.configuration = configuration
        memoryLimit = configuration.memoryLimit ?? Int(clamping: device.recommendedMaxWorkingSetSize)
        state = Mutex(State(persistentSet: persistentSet))
    }

    deinit { state.withLock { held in queue.removeResidencySets([held.persistentSet] + held.attachedSets.values.map(\.residencySet)) } }

    // --- [SUBMISSIONS]

    public func hold(_ retentions: SubmissionRetentions) throws(RenderingError) -> any MTLResidencySet {
        let allocations = retentions.allocations + retentions.resources
        try RenderingError.require(allocations.allSatisfy { allocation in allocation.owningDevice.map { device in device === queue.device } ?? true }, .sameDevice)
        var normalized = retentions
        normalized.allocations = Self.roots(of: allocations)
        normalized.resources = Array(allocations.uniqued(on: ObjectIdentifier.init))
        return try hold(normalized, recycling: false)
    }

    func hold(_ retentions: SubmissionRetentions, recycling: Bool) throws(RenderingError) -> any MTLResidencySet {
        try state.withLock { held throws(RenderingError) in
            let size = held.size(with: retentions.allocations)
            let own = size <= memoryLimit ? 0 : retentions.allocations.reduce(0) { total, root in total + root.allocationBytes }
            try RenderingError.require(own <= memoryLimit, .capacity(own, limit: memoryLimit))
            try RenderingError.require(size <= memoryLimit, .workingSet(bytes: size, limit: memoryLimit))
            let set =
                switch recycling ? held.emptySets.popLast() : nil {
                case let empty?: empty
                case nil: try queue.device.residencySet(label: "Submission residency", capacity: configuration.initialCapacity)
                }
            let views = retentions.resources.compactMap { resource -> (any MTLAllocation)? in
                (resource as? any MTLTexture).flatMap { texture in texture.storageMode != .memoryless && (texture.parent != nil || texture.buffer != nil) ? texture : nil }
            }
            set.addAllocations(retentions.allocations + views)
            set.commit()
            held.charge(retentions.allocations)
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

    package func updatePersistent(adding allocations: some Collection<any MTLAllocation> = [], removing released: some Collection<any MTLAllocation> = [], owner: ObjectIdentifier? = nil) {
        let incoming = Self.roots(of: allocations)
        let staying: Set<ObjectIdentifier> = released.isEmpty ? [] : Set(incoming.map(ObjectIdentifier.init))
        let outgoing = Self.roots(of: released).filter { root in !staying.contains(ObjectIdentifier(root)) }
        state.withLock { held in
            let added = incoming.filter { allocation in
                let id = ObjectIdentifier(allocation)
                let isNew = held.owners[id] == nil
                held.owners[id, default: []].insert(owner)
                return isNew
            }
            let removed = outgoing.filter { allocation in
                let id = ObjectIdentifier(allocation)
                held.owners[id]?.remove(owner)
                return held.owners[id]?.isEmpty == true && held.owners.removeValue(forKey: id) != nil
            }
            held.persistentSet.addAllocations(added)
            held.persistentSet.removeAllocations(removed)
            held.charge(added)
            held.discharge(removed)
            (added.isEmpty && removed.isEmpty ? nil : held.persistentSet)?.commit()
        }
    }

    package func setRequested(_ isRequested: Bool, owner: ObjectIdentifier) {
        state.withLock { held in
            let wasRequested = !held.requesters.isEmpty
            held.requesters = isRequested ? held.requesters.union([owner]) : held.requesters.subtracting([owner])
            switch (wasRequested, held.requesters.isEmpty) {
            case (false, false): held.persistentSet.requestResidency()
            case (true, true): held.persistentSet.endResidency()
            case (false, true), (true, false): ()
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
        (descriptor.label, descriptor.initialCapacity) = (label, capacity)
        return try RenderingError.bridging(as: { error in .creationFailed(.residencySet, error) }, { try makeResidencySet(descriptor: descriptor) })
    }
}
