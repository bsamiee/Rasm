internal import Algorithms
@unsafe @preconcurrency internal import Metal

// --- [TYPES] ---------------------------------------------------------------------------

struct WorkingSet: Sendable {
    struct Change: Sendable {
        var persistent: (added: [any MTLAllocation], removed: [any MTLAllocation]) = ([], [])
        var transient: (added: [any MTLAllocation], removed: [any MTLAllocation]) = ([], [])
    }

    private struct Entry: Sendable {
        let allocation: any MTLAllocation
        let size: Int
        var owners: Set<ObjectIdentifier?> = []
        var frames = 0

        init(_ allocation: any MTLAllocation) {
            self.allocation = allocation
            size = allocation.allocatedSize
        }
    }

    private var entries: [ObjectIdentifier: Entry] = [:]
    private var idle: Set<ObjectIdentifier> = []
    private(set) var size = 0

    // --- [OWNERS]

    mutating func update(adding allocations: some Sequence<any MTLAllocation>, removing released: some Sequence<any MTLAllocation>, owner: ObjectIdentifier?) -> Change {
        var change = Change()
        allocations.filter { $0.isBacked }.forEach { allocation in
            let id = ObjectIdentifier(allocation)
            switch entries[id]?.owners.isEmpty {
            case nil:
                insert(allocation)
                change.persistent.added.append(allocation)
            case true?:
                idle.remove(id)
                change.persistent.added.append(allocation)
                change.transient.removed.append(allocation)
            case false?: ()
            }
            entries[id]?.owners.insert(owner)
        }
        released.forEach { allocation in
            let id = ObjectIdentifier(allocation)
            switch (entries[id]?.owners.remove(owner), entries[id]?.owners.isEmpty, entries[id]?.frames) {
            case (.some, true?, 0?):
                remove(id)
                change.persistent.removed.append(allocation)
            case (.some, true?, _):
                change.persistent.removed.append(allocation)
                change.transient.added.append(allocation)
            default: ()
            }
        }
        return change
    }

    // --- [FRAMES]

    mutating func acquire(_ allocations: [any MTLAllocation], limit: Int) throws(RenderingError) -> Change {
        let backed = allocations.filter { $0.isBacked }
        let unused = idle.subtracting(backed.lazy.map(ObjectIdentifier.init))
        let added = Array(backed.filter { entries[ObjectIdentifier($0)] == nil }.uniqued(on: ObjectIdentifier.init))
        let kept = unused.reduce(size) { total, id in total - (entries[id]?.size ?? 0) }
        let needed = added.reduce(kept) { total, allocation in total.addingReportingOverflow(allocation.allocatedSize).partialValue }
        try RenderingError.require(kept <= limit && added.allSatisfy { $0.allocatedSize <= limit } && needed <= limit, .workingSet(bytes: needed, limit: limit))
        let removed = unused.compactMap { entries[$0]?.allocation }
        unused.forEach { remove($0) }
        added.forEach { insert($0) }
        backed.forEach { allocation in entries[ObjectIdentifier(allocation)]?.frames += 1 }
        idle = []
        return Change(transient: (added, removed))
    }

    mutating func retire(_ allocations: [any MTLAllocation]) {
        allocations.map(ObjectIdentifier.init).filter { (entries[$0]?.frames ?? 0) > 0 }.forEach { id in
            entries[id]?.frames -= 1
            idle.formUnion(entries[id].map { $0.frames == 0 && $0.owners.isEmpty } == true ? [id] : [])
        }
    }

    mutating func flush() -> Change {
        let removed = idle.compactMap { entries[$0]?.allocation }
        idle.forEach { remove($0) }
        idle = []
        return Change(transient: ([], removed))
    }

    // --- [ENTRIES]

    private mutating func insert(_ allocation: any MTLAllocation) {
        let entry = Entry(allocation)
        entries[ObjectIdentifier(allocation)] = entry
        size += entry.size
    }

    private mutating func remove(_ id: ObjectIdentifier) { size -= entries.removeValue(forKey: id)?.size ?? 0 }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension MTLAllocation { fileprivate var isBacked: Bool { (self as? any MTLTexture)?.storageMode != .memoryless } }
