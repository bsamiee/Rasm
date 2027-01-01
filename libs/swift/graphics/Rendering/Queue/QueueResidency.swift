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
        struct Owner { weak let object: AnyObject? }

        let residencySet: any MTLResidencySet
        let owner: Owner?
        let layer: Owner?
        let evictable: Bool

        var isExpired: Bool { owner.map { $0.object == nil } == true || layer.map { $0.object == nil } == true }

        func detach(from queue: any MTL4CommandQueue) -> any MTLResidencySet {
            queue.removeResidencySet(residencySet)
            return residencySet
        }
    }

    private struct Registration: Sendable {
        let source: any MTLAllocation
        let roots: [any MTLAllocation]
        var owners: Set<ObjectIdentifier?> = []

        init(_ source: any MTLAllocation) {
            self.source = source
            roots = QueueResidency.roots(of: CollectionOfOne(source))
        }
    }

    private struct Charges {
        private var roots: [ObjectIdentifier: (count: Int, bytes: Int)] = [:]
        private(set) var bytes: Int128 = 0

        var count: Int { roots.count }

        func demand(for allocations: [any MTLAllocation]) -> Int128 { allocations.reduce(bytes) { total, root in total + (roots[ObjectIdentifier(root)] == nil ? Int128(root.allocationBytes) : 0) } }

        @discardableResult mutating func add(_ root: any MTLAllocation) -> Bool {
            let id = ObjectIdentifier(root)
            let held = roots[id] ?? (0, root.allocationBytes)
            roots[id] = (held.count + 1, held.bytes)
            bytes += held.count == 0 ? Int128(held.bytes) : 0
            return held.count == 0
        }

        @discardableResult mutating func remove(_ root: any MTLAllocation) -> Bool {
            let id = ObjectIdentifier(root)
            switch roots[id] {
            case let held? where held.count == 1:
                roots[id] = nil
                bytes -= Int128(held.bytes)
                return true
            default:
                roots[id]?.count -= 1
                return false
            }
        }
    }

    private struct State: ~Copyable {
        let persistentSet: any MTLResidencySet
        var registrations: [ObjectIdentifier: Registration] = [:]
        var persistent = Charges()
        var requests = 0
        var attachedSets: OrderedDictionary<ObjectIdentifier, AttachedSet> = [:]
        var submitted: [ObjectIdentifier: (set: any MTLResidencySet, retentions: SubmissionRetentions)] = [:]
        var emptySets: [any MTLResidencySet] = []
        var working = Charges()

        mutating func reserve(_ roots: [any MTLAllocation], limit: Int) throws(RenderingError) {
            let bytes = working.demand(for: roots)
            func refusal() -> RenderingError.Requirement {
                let own = roots.reduce(Int128.zero) { total, root in total + Int128(root.allocationBytes) }
                return own > limit ? .capacity(Int(clamping: own), limit: limit) : .workingSet(bytes: Int(clamping: bytes), limit: limit)
            }
            try RenderingError.require(bytes <= limit, refusal())
            roots.forEach { root in working.add(root) }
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

    deinit {
        state.withLock { held in
            (held.requests > 0 ? held.persistentSet : nil)?.endResidency()
            queue.removeResidencySets([held.persistentSet] + held.attachedSets.values.map(\.residencySet))
        }
    }

    // --- [SUBMISSIONS] -----------------------------------------------------------------

    public func hold(_ retentions: SubmissionRetentions) throws(RenderingError) -> any MTLResidencySet {
        let allocations = chain(retentions.allocations, retentions.resources)
        var retained = retentions
        retained.resources = Array(allocations.uniqued(on: ObjectIdentifier.init))
        try RenderingError.require(retained.resources.allSatisfy { allocation in allocation.owningDevice.map { device in device === queue.device } ?? true }, .sameDevice)
        retained.allocations = Self.roots(of: retained.resources)
        return try hold(retained, recycling: false)
    }

    func hold(_ retentions: SubmissionRetentions, recycling: Bool) throws(RenderingError) -> any MTLResidencySet {
        try RenderingError.require(retentions.argumentTables.allSatisfy { table in table.device === queue.device }, .sameDevice)
        let views = retentions.resources.compactMap(Self.residentView)
        let recycled = try state.withLock { held throws(RenderingError) in
            try held.reserve(retentions.allocations, limit: memoryLimit)
            return recycling ? held.emptySets.popLast() : nil
        }
        let set = try Result { () throws(RenderingError) in
            try recycled.value { () throws(RenderingError) in try queue.device.residencySet(label: "Submission residency", capacity: max(initialCapacity, retentions.allocations.count + views.count)) }
        }.mapError { error in
            state.withLock { held in retentions.allocations.forEach { root in held.working.remove(root) } }
            return error
        }.get()
        set.addAllocations(retentions.allocations)
        (views.isEmpty ? nil : set)?.addAllocations(views)
        set.commit()
        state.withLock { held in held.submitted[ObjectIdentifier(set)] = (set, retentions) }
        return set
    }

    public func release(_ submitted: any MTLResidencySet) { release(submitted, recycling: false) }

    func releaseIdleMemory() { extendLifetime(state.withLock { held in exchange(&held.emptySets, with: []) }) }

    func fits(_ roots: [any MTLAllocation]) -> Bool { state.withLock { held in held.working.demand(for: roots) <= memoryLimit } }

    func release(_ submitted: any MTLResidencySet, recycling: Bool) {
        let active = state.withLock { held in held.submitted.removeValue(forKey: ObjectIdentifier(submitted)) }
        active?.set.removeAllAllocations()
        active?.set.commit()
        state.withLock { held in
            active?.retentions.allocations.forEach { root in held.working.remove(root) }
            held.emptySets.append(contentsOf: recycling ? active.map { [$0.set] } ?? [] : [])
        }
        extendLifetime(active)
    }

    // --- [PERSISTENT_ALLOCATIONS] ------------------------------------------------------

    public var persistentUsage: (allocations: Int, bytes: UInt64) { state.withLock { held in (held.persistent.count, UInt64(clamping: held.persistent.bytes)) } }

    public func registerPersistent(_ allocations: some Collection<any MTLAllocation>) throws(RenderingError) {
        try RenderingError.require(allocations.allSatisfy { allocation in allocation.owningDevice.map { device in device === queue.device } ?? true }, .sameDevice)
        updatePersistent(adding: allocations)
    }

    public func removePersistent(_ allocations: some Collection<any MTLAllocation>) { updatePersistent(removing: allocations) }

    package func updatePersistent(adding allocations: some Sequence<any MTLAllocation> = [], removing released: some Sequence<any MTLAllocation> = [], owner: ObjectIdentifier? = nil) {
        let incoming = allocations.uniqued(on: ObjectIdentifier.init).map(Registration.init)
        let outgoing = released.map(ObjectIdentifier.init)
        let staying: Set<ObjectIdentifier> = outgoing.isEmpty ? [] : Set(incoming.lazy.map { ObjectIdentifier($0.source) })
        let retired = state.withLock { held in
            let previous = held.requests
            let added = incoming.filter { entry in
                let id = ObjectIdentifier(entry.source)
                let inserted = held.registrations[id, default: entry].owners.insert(owner).inserted
                held.requests += inserted && owner != nil && !entry.roots.isEmpty ? 1 : 0
                return inserted && held.registrations[id]?.owners.count == 1
            }
            let removed = outgoing.compactMap { id -> Registration? in
                let removed = !staying.contains(id) && held.registrations[id]?.owners.remove(owner) != nil
                held.requests -= removed && owner != nil && held.registrations[id]?.roots.isEmpty == false ? 1 : 0
                return removed && held.registrations[id]?.owners.isEmpty == true ? held.registrations.removeValue(forKey: id) : nil
            }
            let first = added.flatMap(\.roots).filter { root in held.persistent.add(root) }
            let last = removed.flatMap(\.roots).filter { root in held.persistent.remove(root) }
            first.forEach { root in held.working.add(root) }
            last.forEach { root in held.working.remove(root) }
            let additions = first + added.compactMap { Self.residentView($0.source) }
            let removals = last + removed.compactMap { Self.residentView($0.source) }
            let changed = additions.isEmpty && removals.isEmpty ? nil : held.persistentSet
            changed?.addAllocations(additions)
            changed?.removeAllocations(removals)
            changed?.commit()
            switch (previous, held.requests) {
            case (0, 1...): held.persistentSet.requestResidency()
            case (1..., 0): held.persistentSet.endResidency()
            default: ()
            }
            return removed
        }
        extendLifetime(retired)
    }

    package static func roots(of allocations: some Sequence<any MTLAllocation>) -> [any MTLAllocation] { Array(allocations.lazy.flatMap(\.residentAllocations).uniqued(on: ObjectIdentifier.init)) }

    private static func residentView(_ resource: any MTLAllocation) -> (any MTLAllocation)? {
        (resource as? any MTLTexture).flatMap { texture in texture.storageMode != .memoryless && (texture.parent != nil || texture.buffer != nil) ? texture : nil }
    }

    // --- [ATTACHED_SETS] ---------------------------------------------------------------

    public var activeQueueSetCount: Int { state.withLock { held in held.attachedSets.count + 1 } }

    public func attachLayer(_ layer: CAMetalLayer, owner: AnyObject? = nil, evictable: Bool = true) throws(RenderingError) {
        do throws(RenderingError) {
            try RenderingError.require(layer.device === queue.device, .sameDevice)
            try attach(AttachedSet(residencySet: layer.residencySet, owner: owner.map { AttachedSet.Owner(object: $0) }, layer: AttachedSet.Owner(object: layer), evictable: evictable))
        } catch {
            detachLayer(layer)
            throw error
        }
    }

    public func attachSet(_ residencySet: any MTLResidencySet, owner: AnyObject? = nil, evictable: Bool = true) throws(RenderingError) {
        try attach(AttachedSet(residencySet: residencySet, owner: owner.map { AttachedSet.Owner(object: $0) }, layer: nil, evictable: evictable))
    }

    private func attach(_ attachment: AttachedSet) throws(RenderingError) {
        try RenderingError.require(attachment.residencySet.device === queue.device, .sameDevice)
        let id = ObjectIdentifier(attachment.residencySet)
        let layer = attachment.layer?.object
        let retired = try state.withLock { held throws(RenderingError) in
            let prior = held.attachedSets.removeValue(forKey: id)?.residencySet
            let obsolete = held.attachedSets.elements.filter { _, entry in entry.isExpired || (layer != nil && entry.layer?.object === layer) }.map(\.key)
            let count = held.attachedSets.count + 2 - obsolete.count
            let oldest = count > Self.maximumQueueResidencySets ? held.attachedSets.elements.first { _, entry in entry.evictable } : nil
            try RenderingError.require(count <= Self.maximumQueueResidencySets || oldest != nil, .capacity(count, limit: Self.maximumQueueResidencySets))
            let removed = (obsolete + (oldest.map { [$0.key] } ?? [])).compactMap { held.attachedSets.removeValue(forKey: $0)?.detach(from: queue) }
            held.attachedSets[id] = attachment
            (prior == nil ? queue : nil)?.addResidencySet(attachment.residencySet)
            return removed
        }
        extendLifetime(retired)
    }

    public func detachLayer(_ layer: CAMetalLayer) { detach { sets in sets.elements.first { $0.value.layer?.object === layer }?.key } }
    public func detachSet(_ residencySet: any MTLResidencySet) { detach { _ in ObjectIdentifier(residencySet) } }

    private func detach(_ key: (OrderedDictionary<ObjectIdentifier, AttachedSet>) -> ObjectIdentifier?) {
        extendLifetime(state.withLock { held in key(held.attachedSets).flatMap { held.attachedSets.removeValue(forKey: $0)?.detach(from: queue) } })
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension MTLDevice {
    fileprivate func residencySet(label: String, capacity: Int) throws(RenderingError) -> any MTLResidencySet {
        let descriptor = MTLResidencySetDescriptor()
        (descriptor.label, descriptor.initialCapacity) = (label, max(0, capacity))
        return try RenderingError.bridging(as: { error in .creationFailed(.residencySet, error) }, { try makeResidencySet(descriptor: descriptor) })
    }
}
