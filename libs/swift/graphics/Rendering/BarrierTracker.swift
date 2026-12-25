internal import HashTreeCollections
@unsafe @preconcurrency public import Metal

// --- [TYPES] ---------------------------------------------------------------------------

struct FencePool: ~Copyable, Sendable {
    private let device: any MTLDevice
    private var pooled: [any MTLFence] = []
    private var nextIndex = 0

    init(device: any MTLDevice) { self.device = device }

    mutating func acquire() throws(RenderingError) -> any MTLFence {
        switch nextIndex {
        case pooled.count:
            switch device.makeFence() {
            case let fence?: pooled.append(fence)
            case nil: throw .unavailable(.fence)
            }
        default: ()
        }
        let fence = pooled[nextIndex]
        nextIndex += 1
        return fence
    }

    mutating func reset() { nextIndex = 0 }
}

struct BarrierTracker {
    enum Source {
        case encoder
        case metalFX(any MTLFence)
    }

    struct Access {
        var reads: MTLStages = []
        var writes: MTLStages = []

        var stages: MTLStages { reads.union(writes) }

        mutating func formUnion(_ access: Self) {
            reads.formUnion(access.reads)
            writes.formUnion(access.writes)
        }
    }

    struct Accesses {
        private(set) var regions: [StorageIdentity.Region: Access] = [:]

        init() {}

        init(_ usages: [PassResourceUsage], effect: ObjectIdentifier? = nil) {
            add(usages)
            switch effect {
            case let effect?: regions[StorageIdentity.Region(storage: .metalFX(effect), origin: effect)] = Access(reads: .dispatch, writes: .dispatch)
            case nil: ()
            }
        }

        mutating func replace(with usages: [PassResourceUsage]) {
            regions.removeAll(keepingCapacity: true)
            add(usages)
        }

        private mutating func add(_ usages: [PassResourceUsage]) {
            usages.forEach { usage in
                let access = Access(reads: usage.access.readStages, writes: usage.access.writeStages)
                usage.storageRegions.forEach { region in regions[region, default: Access()].formUnion(access) }
            }
        }

        mutating func include(_ incoming: Self) -> Self {
            var uncovered = Self()
            incoming.regions.forEach { region, access in
                let known = regions[region, default: Access()]
                let new = Access(reads: access.reads.subtracting(known.stages), writes: access.writes.subtracting(known.writes))
                switch new.stages {
                case []: ()
                default:
                    uncovered.regions[region] = new
                    regions[region, default: Access()].formUnion(access)
                }
            }
            return uncovered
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

    private struct Progress {
        var ticket: UInt64 = 0
        var completed: UInt64 = 0

        func isPending(_ recorded: UInt64) -> Bool { recorded == ticket || recorded > completed }
    }

    private struct History {
        var write: (source: Source, stages: MTLStages, ticket: UInt64)?
        var reads: (stages: MTLStages, ticket: UInt64)?
        var effects: [(fence: any MTLFence, ticket: UInt64)] = []

        func pending(at progress: Progress) -> Self? {
            let pending = Self(
                write: write.flatMap { progress.isPending($0.ticket) ? $0 : nil }, reads: reads.flatMap { progress.isPending($0.ticket) ? $0 : nil },
                effects: effects.filter { progress.isPending($0.ticket) })
            return pending.write == nil && pending.reads == nil && pending.effects.isEmpty ? nil : pending
        }

        mutating func record(_ access: Access, from source: Source, at progress: Progress) {
            self = access.writes.isEmpty ? self : Self(write: (source, access.writes, progress.ticket))
            let new = access.reads.subtracting(access.writes)
            switch (source, new.isEmpty) {
            case (.encoder, false):
                let earlier = reads.flatMap { progress.isPending($0.ticket) ? $0.stages : nil } ?? []
                reads = (earlier.union(new), progress.ticket)
            case (.metalFX(let fence), false):
                effects.removeAll { $0.fence === fence || !progress.isPending($0.ticket) }
                effects.append((fence, progress.ticket))
            case (_, true): ()
            }
        }
    }

    private var history: TreeDictionary<StorageIdentity, [StorageIdentity.Region: History]> = [:]
    private var progress = Progress()
    private var command = Accesses()
    private var recorded = 0
    private var sweepsPast = 256

    static var renderStages: MTLStages { [.vertex, .fragment, .tile, .object, .mesh] }
    static var computeStages: MTLStages { [.dispatch, .blit, .accelerationStructure] }
    static var machineLearningStages: MTLStages { .machineLearning }

    static func validate(_ used: MTLStages, stages: MTLStages) throws(RenderingError) { try RenderingError.require(stages.isSuperset(of: used), .encoderStages(stages)) }

    static func validate(_ usages: [PassResourceUsage], stages: MTLStages) throws(RenderingError) {
        try RenderingError.require(usages.allSatisfy { stages.isSuperset(of: $0.access.readStages.union($0.access.writeStages)) }, .encoderStages(stages))
    }

    mutating func beginSubmission(completedThrough completed: UInt64) {
        progress = Progress(ticket: progress.ticket + 1, completed: max(progress.completed, completed))
        switch recorded {
        case ...sweepsPast: ()
        default:
            let progress = self.progress
            history = history.compactMapValues { regions in
                let pending = regions.compactMapValues { $0.pending(at: progress) }
                return pending.isEmpty ? nil : pending
            }
            recorded = 0
            sweepsPast = max(sweepsPast, history.values.reduce(0) { total, regions in total + regions.count })
        }
    }

    mutating func discardHistory() { history = [:] }

    func dependencies(for accesses: Accesses) -> Dependencies {
        accesses.regions.reduce(into: Dependencies()) { dependencies, used in
            let (region, access) = used
            history[region.storage]?.lazy.filter { prior, _ in prior.overlaps(region) }.forEach { prior, earlier in
                let aliases = prior.origin != region.origin
                switch earlier.pending(at: progress) {
                case nil: ()
                case let pending?:
                    switch pending.write {
                    case let write?: dependencies.include(write.source, after: write.stages, before: access.stages, visibility: aliases ? .resourceAlias : .device)
                    case nil: ()
                    }
                    let visibility: MTL4VisibilityOptions = aliases ? .resourceAlias : []
                    dependencies.include(.encoder, after: pending.reads?.stages ?? [], before: access.writes, visibility: visibility)
                    pending.effects.forEach { dependencies.include(.metalFX($0.fence), after: [], before: access.writes, visibility: visibility) }
                }
            }
        }
    }

    mutating func record(_ accesses: Accesses, source: Source) {
        let progress = self.progress
        accesses.regions.forEach { region, access in history[region.storage, default: [:]][region, default: History()].record(access, from: source, at: progress) }
        recorded += accesses.regions.count
    }

    mutating func prepareCommand(
        _ usages: [PassResourceUsage], in encoder: any MTL4CommandEncoder, following queue: Self, accessed: inout Accesses, residency: inout RecordingResidency
    ) throws(RenderingError) {
        let device = encoder.commandBuffer?.device
        try RenderingError.require(usages.allSatisfy { $0.resource.owningDevice.map { $0 === device } ?? true }, .sameDevice)
        command.replace(with: usages)
        let local = dependencies(for: command)
        let (supported, aliasStage): (MTLStages, MTLStages)
        switch encoder as? any MTL4RenderCommandEncoder {
        case .some:
            switch local.barriers.values.first(where: { !$0.isDisjoint(with: [.fragment, .tile]) }) {
            case .some: throw .unmet(.encoderStages(Self.renderStages.subtracting([.fragment, .tile])))
            case nil: (supported, aliasStage) = (Self.renderStages, .vertex)
            }
        case nil: (supported, aliasStage) = (Self.computeStages, .dispatch)
        }
        try Self.validate(usages, stages: supported)
        let prior = queue.dependencies(for: accessed.include(command))
        prior.encodeBarriers(in: encoder, at: .queue)
        prior.encodeFenceWaits(in: encoder, residency: &residency, aliasStage: aliasStage)
        local.encodeBarriers(in: encoder, at: .encoder)
        usages.forEach { residency.retain($0.resource) }
        record(command, source: .encoder)
    }
}
