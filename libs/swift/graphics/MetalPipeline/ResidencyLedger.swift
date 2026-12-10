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

    public init() {}
}

public struct RecordingResidency: ~Copyable, ~Sendable {
    private var seenAllocations: Set<ObjectIdentifier> = []
    private var seenMemoryless: Set<ObjectIdentifier> = []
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
        retentions.argumentTables.append(table)
    }

    public mutating func retain(sampler: any MTLSamplerState) {
        retentions.samplers.append(sampler)
    }

    public mutating func retain(computePipeline: any MTLComputePipelineState) {
        retentions.computePipelines.append(computePipeline)
    }

    public mutating func retain(renderPipeline: any MTLRenderPipelineState) {
        retentions.renderPipelines.append(renderPipeline)
    }

    public mutating func retainMemoryless(_ texture: any MTLTexture) {
        let identifier = ObjectIdentifier(texture)
        if seenMemoryless.insert(identifier).inserted {
            retentions.memorylessTextures.append(texture)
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

    private let state: Mutex<State>

    public init(device: any MTLDevice, queue: any MTL4CommandQueue, initialCapacity: Int = 64) throws(MetalPipelineError) {
        let persistentSet = try Self.makeResidencySet(device: device, label: "MetalPipeline.PersistentResidency", capacity: initialCapacity)
        let transientSet = try Self.makeResidencySet(device: device, label: "MetalPipeline.TransientResidency", capacity: initialCapacity)
        queue.addResidencySets([persistentSet, transientSet])
        self.state = Mutex(State(persistentSet: persistentSet, transientSet: transientSet))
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

    public func registerPersistent(_ allocations: [any MTLAllocation]) {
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

    public func acquireTransient(_ allocations: [any MTLAllocation]) {
        state.withLock { held in
            let additions: [any MTLAllocation] = allocations.compactMap { allocation in
                if let texture = allocation as? any MTLTexture, texture.storageMode == .memoryless {
                    return nil
                }
                let identifier = ObjectIdentifier(allocation)
                guard !held.persistentIdentifiers.contains(identifier) else { return nil }
                if let existing = held.transientRefCounts[identifier] {
                    held.transientRefCounts[identifier] = (existing.allocation, existing.count + 1)
                    return nil
                }
                held.transientRefCounts[identifier] = (allocation, 1)
                return allocation
            }
            if !additions.isEmpty {
                held.transientSet.addAllocations(additions)
            }

            let removals = Self.drainPending(in: &held)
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

    public func retireTransient(_ allocations: [any MTLAllocation]) {
        guard !allocations.isEmpty else { return }
        state.withLock { held in
            held.pendingRelease.append(contentsOf: allocations)
        }
    }

    public func flushPendingTransientReleases() {
        state.withLock { held in
            let removals = Self.drainPending(in: &held)
            if !removals.isEmpty {
                held.transientSet.removeAllocations(removals)
                held.transientSet.commit()
            }
        }
    }

    private static func drainPending(in held: inout State) -> [any MTLAllocation] {
        let pending = held.pendingRelease
        guard !pending.isEmpty else { return [] }
        held.pendingRelease.removeAll(keepingCapacity: true)
        return pending.compactMap { allocation in
            let identifier = ObjectIdentifier(allocation)
            guard let existing = held.transientRefCounts[identifier] else { return nil }
            let remaining = existing.count - 1
            if remaining <= 0 {
                held.transientRefCounts.removeValue(forKey: identifier)
                return existing.allocation
            }
            held.transientRefCounts[identifier] = (existing.allocation, remaining)
            return nil
        }
    }

    private static func makeResidencySet(device: any MTLDevice, label: String, capacity: Int) throws(MetalPipelineError) -> any MTLResidencySet {
        let descriptor = MTLResidencySetDescriptor()
        descriptor.label = label
        descriptor.initialCapacity = max(capacity, 1)
        let residencySet: any MTLResidencySet = try Result(catching: { try device.makeResidencySet(descriptor: descriptor) })
            .mapError { error in MetalPipelineError(subject: label, reason: .resourceCreationFailed("MTLResidencySet: \(error.localizedDescription)")) }
            .get()
        residencySet.commit()
        residencySet.requestResidency()
        return residencySet
    }
}
