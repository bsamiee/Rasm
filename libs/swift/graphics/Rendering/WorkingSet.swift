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
        let size: Int128
        var owners: Set<ObjectIdentifier?> = []
        var frames = 0

        init(_ allocation: any MTLAllocation) {
            self.allocation = allocation
            size = Int128(allocation.allocatedSize)
        }
    }

    private var entries: [ObjectIdentifier: Entry] = [:]
    private var idle: Set<ObjectIdentifier> = []
    private(set) var size: Int128 = 0

    // --- [OWNERS]

    mutating func update(adding allocations: some Sequence<any MTLAllocation>, removing released: some Sequence<any MTLAllocation>, owner: ObjectIdentifier?) -> Change {
        var change = Change()
        allocations.filter(\.isBacked).forEach { allocation in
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
        let backed = allocations.filter(\.isBacked)
        let unused = idle.subtracting(backed.lazy.map(ObjectIdentifier.init))
        let added = Array(backed.lazy.filter { [entries] in entries[ObjectIdentifier($0)] == nil }.uniqued(on: ObjectIdentifier.init))
        let kept = unused.reduce(size) { total, id in total - (entries[id]?.size ?? 0) }
        let needed = added.reduce(kept) { total, allocation in total + Int128(allocation.allocatedSize) }
        try RenderingError.require(needed <= limit, .workingSet(bytes: Int(clamping: needed), limit: limit))
        let removed = unused.compactMap { remove($0) }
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
        let unused = exchange(&idle, with: [])
        return Change(transient: ([], unused.compactMap { remove($0) }))
    }

    // --- [ENTRIES]

    private mutating func insert(_ allocation: any MTLAllocation) {
        let entry = Entry(allocation)
        entries[ObjectIdentifier(allocation)] = entry
        size += entry.size
    }

    @discardableResult private mutating func remove(_ id: ObjectIdentifier) -> (any MTLAllocation)? {
        let entry = entries.removeValue(forKey: id)
        size -= entry?.size ?? 0
        return entry?.allocation
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension MTLAllocation { fileprivate var isBacked: Bool { (self as? any MTLTexture)?.storageMode != .memoryless } }
