@unsafe @preconcurrency public import Metal

// --- [TYPES] ---------------------------------------------------------------------------

public struct FencePool: ~Copyable, Sendable {
    private let device: any MTLDevice
    private var pooled: [any MTLFence] = []
    private var nextIndex = 0

    public init(device: any MTLDevice) { self.device = device }

    public mutating func acquire() throws(RenderingError) -> any MTLFence {
        switch nextIndex {
        case pooled.count:
            switch device.makeFence() {
            case let fence?: pooled.append(fence)
            case nil: throw .init(.unavailable(.fence))
            }
        default: ()
        }
        let fence = pooled[nextIndex]
        nextIndex += 1
        return fence
    }

    public mutating func reset() { nextIndex = 0 }
}

struct BarrierTracker {
    enum Source {
        case encoder
        case metalFX(any MTLFence)
    }

    struct Access {
        let reads: MTLStages
        let writes: MTLStages

        var stages: MTLStages { reads.union(writes) }

        func union(_ access: Self) -> Self { Self(reads: reads.union(access.reads), writes: writes.union(access.writes)) }
    }

    struct Accesses {
        private(set) var storage: [StorageIdentity: [StorageIdentity.Region: Access]]

        private init(storage: [StorageIdentity: [StorageIdentity.Region: Access]]) { self.storage = storage }

        init(_ usages: [PassResourceUsage], effect: ObjectIdentifier? = nil) {
            let effects = effect.map { [StorageIdentity.metalFX($0): [StorageIdentity.Region(origin: $0): Access(reads: .dispatch, writes: .dispatch)]] } ?? [:]
            storage = usages.reduce(into: effects) { storage, usage in
                let access = Access(reads: usage.access.readStages, writes: usage.access.writeStages)
                usage.storageRegions.forEach { backing, region in storage[backing, default: [:]][region] = storage[backing]?[region].map { $0.union(access) } ?? access }
            }
        }

        mutating func include(_ incoming: Self) -> Self {
            let uncovered = incoming.storage.reduce(into: [StorageIdentity: [StorageIdentity.Region: Access]]()) { missing, entry in
                entry.value.forEach { region, access in
                    let known = storage[entry.key]?[region]
                    let new = Access(reads: access.reads.subtracting(known?.stages ?? []), writes: access.writes.subtracting(known?.writes ?? []))
                    switch new.stages {
                    case []: ()
                    default:
                        missing[entry.key, default: [:]][region] = new
                        storage[entry.key, default: [:]][region] = known.map { $0.union(access) } ?? access
                    }
                }
            }
            return Self(storage: uncovered)
        }
    }

    struct Dependencies {
        enum Boundary {
            case encoder
            case queue
        }

        struct Barrier: Hashable {
            let before: MTLStages
            let visibility: MTL4VisibilityOptions

            func hash(into hasher: inout Hasher) {
                hasher.combine(before.rawValue)
                hasher.combine(visibility.rawValue)
            }
        }

        struct FenceWait {
            let fence: any MTLFence
            var stages: MTLStages = []
            var aliasStages: MTLStages = []
        }

        private(set) var barriers: [Barrier: MTLStages] = [:]
        private(set) var fences: [ObjectIdentifier: FenceWait] = [:]

        mutating func include(_ source: Source, after: MTLStages, before: MTLStages, visibility: MTL4VisibilityOptions) {
            switch (source, before.isEmpty, after.isEmpty) {
            case (.encoder, false, false): barriers[Barrier(before: before, visibility: visibility), default: []].formUnion(after)
            case (.metalFX(let fence), false, _):
                let keyPath: WritableKeyPath<FenceWait, MTLStages> = visibility.contains(.resourceAlias) ? \.aliasStages : \.stages
                fences[ObjectIdentifier(fence), default: FenceWait(fence: fence)][keyPath: keyPath].formUnion(before)
            default: ()
            }
        }

        func encodeBarriers(in encoder: any MTL4CommandEncoder, at boundary: Boundary) {
            barriers.forEach { barrier, after in
                let aliases = barriers[Barrier(before: barrier.before, visibility: .resourceAlias)] ?? []
                let device = barriers[Barrier(before: barrier.before, visibility: .device)] ?? []
                let uncovered =
                    switch barrier.visibility {
                    case .resourceAlias: after
                    case .device: after.subtracting(aliases)
                    default: after.subtracting(device.union(aliases))
                    }
                switch (boundary, uncovered.isEmpty) {
                case (_, true): ()
                case (.encoder, false): encoder.barrier(afterEncoderStages: uncovered, beforeEncoderStages: barrier.before, visibilityOptions: barrier.visibility)
                case (.queue, false): encoder.barrier(afterQueueStages: uncovered, beforeStages: barrier.before, visibilityOptions: barrier.visibility)
                }
            }
        }

        func encodeFenceWaits(in encoder: any MTL4CommandEncoder, residency: inout RecordingResidency, aliasStage: MTLStages? = nil) {
            var aliasStages: MTLStages = []
            fences.values.forEach { wait in
                let stages = wait.stages.subtracting(wait.aliasStages)
                let before: MTLStages =
                    switch (wait.aliasStages, aliasStage) {
                    case ([], _), (_, nil): stages
                    case (_, let stage?): stage.union(stages)
                    }
                switch before {
                case []: ()
                default:
                    residency.retain(fence: wait.fence)
                    encoder.waitForFence(wait.fence, beforeEncoderStages: before)
                    aliasStages.formUnion(wait.aliasStages)
                }
            }
            switch (aliasStage, aliasStages) {
            case (_, []), (nil, _): ()
            case (let stage?, let stages): encoder.barrier(afterEncoderStages: stage, beforeEncoderStages: stages, visibilityOptions: .resourceAlias)
            }
        }
    }

    private struct History {
        var write: (source: Source, stages: MTLStages, ticket: UInt64)?
        var encoderReads: [UInt64: MTLStages] = [:]
        var metalFXReads: [ObjectIdentifier: (fence: any MTLFence, ticket: UInt64)] = [:]

        func pending(after completed: UInt64) -> Self? {
            let pending = Self(
                write: write.flatMap { $0.ticket > completed ? $0 : nil }, encoderReads: encoderReads.filter { ticket, _ in ticket > completed },
                metalFXReads: metalFXReads.filter { _, access in access.ticket > completed })
            return pending.write == nil && pending.encoderReads.isEmpty && pending.metalFXReads.isEmpty ? nil : pending
        }

        mutating func record(_ access: Access, from source: Source, ticket: UInt64) {
            write = access.writes.isEmpty ? write : (source, access.writes, ticket)
            let reads = access.reads.subtracting(access.writes)
            switch (source, reads.isEmpty) {
            case (.encoder, false): encoderReads[ticket, default: []].formUnion(reads)
            case (.metalFX(let fence), false): metalFXReads[ObjectIdentifier(fence)] = (fence, ticket)
            default: ()
            }
        }
    }

    private var history: [StorageIdentity: [StorageIdentity.Region: History]] = [:]
    private var ticket: UInt64 = 0
    private var completedThrough: UInt64 = 0

    static var renderStages: MTLStages { [.vertex, .fragment, .tile, .object, .mesh] }
    static var computeStages: MTLStages { [.dispatch, .blit, .accelerationStructure] }
    static var machineLearningStages: MTLStages { .machineLearning }

    static func validate(_ used: MTLStages, stages: MTLStages) throws(RenderingError) { try RenderingError.require(stages.isSuperset(of: used), .encoderStages(stages)) }

    static func validate(_ usages: [PassResourceUsage], stages: MTLStages) throws(RenderingError) {
        try RenderingError.require(usages.allSatisfy { stages.isSuperset(of: $0.access.readStages.union($0.access.writeStages)) }, .encoderStages(stages))
    }

    mutating func beginSubmission(completedThrough completed: UInt64) {
        ticket += 1
        switch completed {
        case let completed where completed > completedThrough:
            completedThrough = completed
            history = history.compactMapValues { regions in
                let pending = regions.compactMapValues { $0.pending(after: completed) }
                return pending.isEmpty ? nil : pending
            }
        default: ()
        }
    }

    mutating func discardHistory() { history.removeAll(keepingCapacity: true) }

    func dependencies(for accesses: Accesses) -> Dependencies {
        accesses.storage.reduce(into: Dependencies()) { dependencies, storage in
            history[storage.key]?.forEach { prior, previous in
                storage.value.lazy.filter { prior.overlaps($0.key) }.forEach { region, access in
                    let aliases = prior.origin != region.origin
                    previous.write.map { write in dependencies.include(write.source, after: write.stages, before: access.stages, visibility: aliases ? .resourceAlias : .device) }
                    switch access.writes {
                    case []: ()
                    case let writes:
                        let visibility: MTL4VisibilityOptions = aliases ? .resourceAlias : []
                        let readers = previous.encoderReads.values.reduce(MTLStages()) { stages, reader in stages.union(reader) }
                        dependencies.include(.encoder, after: readers, before: writes, visibility: visibility)
                        previous.metalFXReads.values.forEach { dependencies.include(.metalFX($0.fence), after: [], before: writes, visibility: visibility) }
                    }
                }
            }
        }
    }

    mutating func record(_ accesses: Accesses, source: Source) {
        accesses.storage.forEach { backing, regions in
            regions.forEach { region, access in
                switch access.writes {
                case []: ()
                default: history[backing, default: [:]][region] = History()
                }
                history[backing, default: [:]][region, default: History()].record(access, from: source, ticket: ticket)
            }
        }
    }

    func prepareCommand(
        _ usages: [PassResourceUsage], in encoder: any MTL4CommandEncoder, following queue: Self, accessed: inout Accesses, residency: inout RecordingResidency
    ) throws(RenderingError) -> Accesses {
        let device = encoder.commandBuffer?.device
        try RenderingError.require(usages.allSatisfy { $0.resource.owningDevice.map { $0 === device } ?? true }, .sameDevice)
        let accesses = Accesses(usages)
        let local = dependencies(for: accesses)
        let (supported, aliasStage): (MTLStages, MTLStages)
        switch encoder as? any MTL4RenderCommandEncoder {
        case .some:
            switch local.barriers.values.first(where: { !$0.isDisjoint(with: [.fragment, .tile]) }) {
            case .some: throw .init(.unmet(.encoderStages(Self.renderStages.subtracting([.fragment, .tile]))))
            case nil: (supported, aliasStage) = (Self.renderStages, .vertex)
            }
        case nil: (supported, aliasStage) = (Self.computeStages, .dispatch)
        }
        try Self.validate(usages, stages: supported)
        let prior = queue.dependencies(for: accessed.include(accesses))
        prior.encodeBarriers(in: encoder, at: .queue)
        prior.encodeFenceWaits(in: encoder, residency: &residency, aliasStage: aliasStage)
        local.encodeBarriers(in: encoder, at: .encoder)
        usages.forEach { residency.retain($0.resource) }
        return accesses
    }
}
