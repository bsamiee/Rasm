internal import HashTreeCollections
@unsafe @preconcurrency internal import Metal

// --- [TYPES] ---------------------------------------------------------------------------

struct BarrierTracker: Sendable {
    struct Accesses: Sendable {
        private(set) var regions: [StorageIdentity.Region: ResourceAccess] = [:]

        init(_ usages: [PassResourceUsage] = []) { replace(with: usages) }

        mutating func replace(with usages: [PassResourceUsage]) {
            regions.removeAll(keepingCapacity: true)
            usages.lazy.filter { !$0.access.stages.isEmpty }.forEach { usage in
                usage.storageRegions.lazy.filter { $0.bytes?.isEmpty != true }.forEach { region in regions[region, default: ResourceAccess()].formUnion(usage.access) }
            }
        }

        mutating func include(_ incoming: Self) -> Self {
            var uncovered = Self()
            incoming.regions.forEach { region, access in
                let known = regions[region, default: ResourceAccess()]
                let new = ResourceAccess(reads: access.reads.subtracting(known.stages), writes: access.writes.subtracting(known.writes))
                uncovered.regions[region] = new.stages.isEmpty ? nil : new
                regions[region, default: ResourceAccess()].formUnion(access)
            }
            return uncovered
        }
    }

    struct Barriers: Sendable {
        enum Boundary {
            case encoder
            case queue
        }

        struct Wait: Hashable, Sendable {
            fileprivate let stages: MTLStages.RawValue
            fileprivate let options: MTL4VisibilityOptions.RawValue

            init(before: MTLStages, visibility: MTL4VisibilityOptions) { (stages, options) = (before.rawValue, visibility.rawValue) }
        }

        private(set) var waits: [Wait: MTLStages] = [:]
        private(set) var framework: MTLStages = []

        var isEmpty: Bool { waits.isEmpty && framework.isEmpty }
        var producers: MTLStages { waits.values.reduce([]) { stages, after in stages.union(after) } }

        mutating func include(after: MTLStages, before: MTLStages, visibility: MTL4VisibilityOptions) {
            switch (after.isEmpty, before.isEmpty) {
            case (false, false): waits[Wait(before: before, visibility: visibility), default: []].formUnion(after)
            default: ()
            }
        }

        mutating func waitForFramework(before stages: MTLStages, isAlias: Bool = false) {
            framework.formUnion(stages)
            include(after: isAlias ? .dispatch : [], before: stages, visibility: [.device, .resourceAlias])
        }

        func encode(in encoder: any MTL4CommandEncoder, at boundary: Boundary, fence: any MTLFence) {
            waits.forEach { wait, after in
                let (before, visibility) = (MTLStages(rawValue: wait.stages), MTL4VisibilityOptions(rawValue: wait.options))
                switch boundary {
                case .encoder: encoder.barrier(afterEncoderStages: after, beforeEncoderStages: before, visibilityOptions: visibility)
                case .queue: encoder.barrier(afterQueueStages: after, beforeStages: before, visibilityOptions: visibility)
                }
            }
            (framework.isEmpty ? nil : encoder)?.waitForFence(fence, beforeEncoderStages: framework)
        }
    }

    private struct Mark: Sendable {
        let region: StorageIdentity.Region
        let access: ResourceAccess
        let submission: UInt64
        let isFramework: Bool

        func remaining(after written: [StorageIdentity.Region]) -> [Self] {
            let parts: [StorageIdentity.Region] = written.reduce([region]) { parts, taken in parts.flatMap { part in part.subtracting(taken) } }
            return parts.map { part in Self(region: part, access: access, submission: submission, isFramework: isFramework) }
        }
    }

    private var history: TreeDictionary<StorageIdentity, [Mark]> = [:]
    private var submission: UInt64 = 0
    private var completed: UInt64 = 0
    private var recorded = 0
    private var mappings: [ObjectIdentifier: (texture: any MTLTexture, pages: VolumePages)] = [:]
    private var sweepsPast = 0

    private var frameworkSubmission: UInt64?
    var followsFramework: Bool { frameworkSubmission.map { id in id == submission || id > completed } ?? false }

    // --- [SUBMISSIONS]

    mutating func beginSubmission(_ id: UInt64, completedThrough: UInt64) {
        let (previous, retired) = (submission, completed)
        (submission, completed) = (id, completedThrough)
        switch completed {
        case previous...: discardHistory()
        case _ where completed > retired && recorded > sweepsPast:
            history = history.compactMapValues { marks in
                let live = marks.filter(isPending)
                return live.isEmpty ? nil : live
            }
            (recorded, sweepsPast) = (0, history.values.reduce(0) { total, marks in total + marks.count })
        default: ()
        }
    }

    mutating func discardHistory(when isStale: Bool = true) { self = isStale ? Self(submission: submission, completed: completed, mappings: mappings) : self }

    private func isPending(_ mark: Mark) -> Bool { mark.submission == submission || mark.submission > completed }

    // --- [ACCESSES]

    func barriers(for accesses: Accesses) -> Barriers {
        accesses.regions.reduce(into: Barriers()) { barriers, used in
            let (region, access) = used
            history[region.storage]?.lazy.filter { mark in isPending(mark) && mark.region.overlaps(region) }.forEach { mark in
                let isAlias = mark.region.origin != region.origin || mark.access.writes.contains(.resourceState)
                let alias: MTL4VisibilityOptions = isAlias ? .resourceAlias : []
                let earlier = mark.isFramework ? ResourceAccess() : mark.access
                barriers.include(after: earlier.writes, before: access.stages, visibility: alias.union(.device))
                barriers.include(after: earlier.reads.subtracting(earlier.writes), before: access.writes, visibility: alias)
                let followers = mark.access.writes.isEmpty ? access.writes : access.stages
                barriers.waitForFramework(before: mark.isFramework ? followers : [], isAlias: isAlias)
            }
        }
    }

    mutating func record(_ accesses: Accesses) { record(accesses, isFramework: false) }
    mutating func recordFramework(_ usages: [PassResourceUsage]) {
        frameworkSubmission = submission
        record(Accesses(usages), isFramework: true)
    }

    mutating func settleFramework() {
        frameworkSubmission = nil
        history = history.mapValues { marks in
            marks.map { mark in mark.isFramework ? Mark(region: mark.region, access: mark.access.staged(in: .dispatch), submission: mark.submission, isFramework: false) : mark }
        }
    }

    private mutating func record(_ accesses: Accesses, isFramework: Bool) {
        func append(_ storage: StorageIdentity, _ used: [(key: StorageIdentity.Region, value: ResourceAccess)]) {
            let incoming = used.map { region, access in Mark(region: region, access: access, submission: submission, isFramework: isFramework) }
            let written = used.compactMap { region, access in access.writes.isEmpty ? nil : region }
            let earlier = (history[storage] ?? []).filter { mark in
                let replacing = accesses.regions[mark.region]
                return isPending(mark) && (replacing?.writes.isEmpty ?? true) && (mark.submission != submission || mark.isFramework != isFramework || replacing != mark.access)
            }
            history[storage] = (written.isEmpty ? earlier : earlier.flatMap { mark in mark.remaining(after: written) }) + incoming
        }
        switch accesses.regions.first {
        case nil: ()
        case let use? where accesses.regions.count == 1: append(use.key.storage, [use])
        case .some: Dictionary(grouping: accesses.regions, by: \.key.storage).forEach { storage, used in append(storage, used) }
        }
        recorded += accesses.regions.count
    }

    // --- [MAPPINGS]

    mutating func mapPages(of allocation: any MTLAllocation) {
        let texture = (allocation as? any MTLTexture)?.storageRoot as? any MTLTexture
        switch (texture, texture.flatMap(VolumePages.of)) {
        case (let texture?, let pages?) where mappings[ObjectIdentifier(texture)] == nil && pages.needsMapping:
            mappings[ObjectIdentifier(texture)] = (texture, pages)
            record(Accesses([PassResourceUsage(resource: texture, access: .write(stages: .resourceState))]))
        default: ()
        }
    }

    mutating func updateMappings(on queue: any MTL4CommandQueue) { exchange(&mappings, with: [:]).values.forEach { texture, pages in pages.map(texture, on: queue) } }
}
