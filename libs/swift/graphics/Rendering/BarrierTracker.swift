internal import HashTreeCollections
@unsafe @preconcurrency public import Metal

// --- [TYPES] ---------------------------------------------------------------------------

struct BarrierTracker: Sendable {
    struct Access: Sendable {
        var reads: MTLStages = []
        var writes: MTLStages = []

        var stages: MTLStages { reads.union(writes) }

        mutating func formUnion(_ access: Self) {
            reads.formUnion(access.reads)
            writes.formUnion(access.writes)
        }
    }

    struct Accesses: Sendable {
        private(set) var regions: [StorageIdentity.Region: Access] = [:]

        init(_ usages: [PassResourceUsage] = []) { add(usages) }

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
                uncovered.regions[region] = new.stages.isEmpty ? nil : new
                regions[region, default: Access()].formUnion(access)
            }
            return uncovered
        }
    }

    struct Barriers: Sendable {
        enum Boundary {
            case encoder
            case queue
        }

        private var waits: [MTLStages.RawValue: (after: MTLStages, visibility: MTL4VisibilityOptions)] = [:]

        var isEmpty: Bool { waits.isEmpty }
        var producers: MTLStages { waits.values.reduce(into: []) { stages, wait in stages.formUnion(wait.after) } }

        mutating func include(after: MTLStages, before: MTLStages, visibility: MTL4VisibilityOptions) {
            switch after.isEmpty || before.isEmpty {
            case true: ()
            case false:
                let known = waits[before.rawValue] ?? ([], [])
                waits[before.rawValue] = (known.after.union(after), known.visibility.union(visibility))
            }
        }

        func encode(in encoder: any MTL4CommandEncoder, at boundary: Boundary, fence: any MTLFence, bridge: MTLStages) {
            waits.forEach { stages, wait in
                let before = MTLStages(rawValue: stages)
                let after = wait.after.subtracting(.framework)
                switch (boundary, after.isEmpty) {
                case (_, true): ()
                case (.encoder, false): encoder.barrier(afterEncoderStages: after, beforeEncoderStages: before, visibilityOptions: wait.visibility)
                case (.queue, false): encoder.barrier(afterQueueStages: after, beforeStages: before, visibilityOptions: wait.visibility)
                }
                switch (wait.after.contains(.framework), wait.visibility.contains(.resourceAlias)) {
                case (false, _): ()
                case (true, false): encoder.waitForFence(fence, beforeEncoderStages: before)
                case (true, true):
                    encoder.waitForFence(fence, beforeEncoderStages: before.union(bridge))
                    encoder.barrier(afterEncoderStages: bridge, beforeEncoderStages: before, visibilityOptions: .resourceAlias)
                }
            }
        }
    }

    private struct Mark: Sendable {
        var stages: MTLStages
        var submission: UInt64
    }

    private struct History: Sendable {
        var write: Mark?
        var read: Mark?
    }

    private var history: TreeDictionary<StorageIdentity, [StorageIdentity.Region: History]> = [:]
    private var submission: UInt64 = 0
    private var completed: UInt64 = 0
    private var recorded = 0
    private var sweepsPast = 256

    // --- [SUBMISSIONS]

    mutating func beginSubmission(completedThrough: UInt64) {
        submission += 1
        completed = max(completed, completedThrough)
        switch recorded > sweepsPast {
        case false: ()
        case true:
            let swept = history.compactMapValues { regions in
                let kept = regions.compactMapValues { held in pending(held) }
                return kept.isEmpty ? nil : kept
            }
            history = swept
            recorded = 0
            sweepsPast = max(256, history.values.reduce(0) { total, regions in total + regions.count })
        }
    }

    mutating func discardHistory() { history = [:] }

    private func pending(_ mark: Mark?) -> Mark? { mark.flatMap { mark in mark.submission == submission || mark.submission > completed ? mark : nil } }

    private func pending(_ history: History) -> History? {
        let (write, read) = (pending(history.write), pending(history.read))
        return write == nil && read == nil ? nil : History(write: write, read: read)
    }

    // --- [ACCESSES]

    func barriers(for accesses: Accesses) -> Barriers {
        accesses.regions.reduce(into: Barriers()) { barriers, used in
            let (region, access) = used
            history[region.storage]?.lazy.filter { earlier, _ in earlier.overlaps(region) }.forEach { earlier, held in
                let alias: MTL4VisibilityOptions = earlier.origin == region.origin ? [] : .resourceAlias
                barriers.include(after: pending(held.write)?.stages ?? [], before: access.stages, visibility: alias.union(.device))
                barriers.include(after: pending(held.read)?.stages ?? [], before: access.writes, visibility: alias)
            }
        }
    }

    mutating func record(_ accesses: Accesses) {
        accesses.regions.forEach { region, access in
            let held = history[region.storage]?[region]
            let read = access.reads.subtracting(access.writes)
            let earlier = access.writes.isEmpty ? held : History(write: Mark(stages: access.writes, submission: submission))
            let readers = (pending(earlier?.read)?.stages ?? []).union(read)
            history[region.storage, default: [:]][region] = History(write: earlier?.write, read: read.isEmpty ? earlier?.read : Mark(stages: readers, submission: submission))
        }
        recorded += accesses.regions.count
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension MTLStages { static let framework = Self(rawValue: 1 << 62) }
