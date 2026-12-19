internal import OrderedCollections

// --- [MODELS] --------------------------------------------------------------------------

private struct CacheEntry<Value> {
    let value: Value
    let cost: UInt128
    let pinned: Bool
}

extension CacheEntry: Sendable where Value: Sendable {}

public struct BoundedCache<Key: Hashable, Value> {
    // --- [LIMITS]

    public let capacity: Int
    public let costLimit: Int?
    private let entryPolicy: (@Sendable (Key, Value) -> (cost: Int, pinned: Bool))?

    public init(capacity: Int, costLimit: Int? = nil, entryPolicy: (@Sendable (Key, Value) -> (cost: Int, pinned: Bool))? = nil) {
        self.capacity = max(1, capacity)
        self.costLimit = costLimit.map { max(0, $0) }
        self.entryPolicy = entryPolicy
    }

    // --- [LOOKUPS]

    private var entries: OrderedDictionary<Key, CacheEntry<Value>> = [:]
    public private(set) var totalCost: UInt128 = .zero
    public var count: Int { entries.count }
    public var isEmpty: Bool { entries.isEmpty }

    public subscript(key: Key) -> Value? {
        get { entries[key]?.value }
        set {
            switch newValue {
            case let value?: insert(value, forKey: key)
            case nil: removeValue(forKey: key)
            }
        }
    }

    public mutating func touch(_ key: Key, updating update: ((Value) -> Value)? = nil) -> Value? {
        entries.index(forKey: key).flatMap { index in
            let previous = entries.values[index]
            let replacement = update.map { entry($0(previous.value), forKey: key) }
            _ = replacement.map { revised in
                entries.values[index] = revised
                totalCost = totalCost - previous.cost + revised.cost
            }
            markRecent(index)
            switch replacement {
            case let revised? where revised.cost > previous.cost || (previous.pinned && !revised.pinned):
                _ = evictOverflow(afterInserting: key)
                return entries[key]?.value
            case let revised?: return revised.value
            case nil: return previous.value
            }
        }
    }

    // --- [MUTATIONS]

    @discardableResult public mutating func insert(_ value: Value, forKey key: Key) -> [(key: Key, value: Value)] {
        let entry = entry(value, forKey: key)
        let (previous, index) = entries.updateValue(entry, forKey: key, insertingAt: entries.count)
        markRecent(index)
        totalCost = totalCost - (previous?.cost ?? .zero) + entry.cost
        return evictOverflow(afterInserting: key)
    }

    @discardableResult public mutating func removeValue(forKey key: Key) -> Value? {
        entries.removeValue(forKey: key).map { entry in
            totalCost -= entry.cost
            return entry.value
        }
    }

    @discardableResult public mutating func removeAll(where predicate: (Key, Value) -> Bool) -> [(key: Key, value: Value)] {
        evict(entries.elements.filter { key, entry in predicate(key, entry.value) })
    }

    public mutating func removeAll() {
        entries.removeAll()
        totalCost = .zero
    }

    // --- [EVICTION]

    private func entry(_ value: Value, forKey key: Key) -> CacheEntry<Value> {
        let policy = entryPolicy?(key, value) ?? (cost: 1, pinned: false)
        return CacheEntry(value: value, cost: UInt128(clamping: policy.cost), pinned: policy.pinned)
    }

    private mutating func markRecent(_ index: Int) {
        switch index {
        case (entries.count - 1): ()
        default: entries.moveSubrange(index...index, to: entries.count)
        }
    }

    private mutating func evictOverflow(afterInserting key: Key) -> [(key: Key, value: Value)] {
        let excessCount = max(0, entries.count - capacity)
        let excessCost = costLimit.map { totalCost - min(totalCost, UInt128($0)) } ?? .zero
        switch (excessCount, excessCost) {
        case (0, 0): return []
        default:
            let victims = Array(
                sequence(state: (candidates: entries.lazy.filter { _, entry in !entry.pinned }.makeIterator(), count: excessCount, cost: excessCost)) {
                    state -> OrderedDictionary<Key, CacheEntry<Value>>.Element? in
                    switch (state.count, state.cost) {
                    case (0, 0): nil
                    default:
                        state.candidates.next().map { candidate in
                            state.count = max(0, state.count - 1)
                            state.cost -= min(state.cost, candidate.value.cost)
                            return candidate
                        }
                    }
                })
            switch victims.last {
            case let incoming? where incoming.key == key: return evict([incoming])
            default: return evict(victims)
            }
        }
    }

    private mutating func evict(_ victims: [OrderedDictionary<Key, CacheEntry<Value>>.Element]) -> [(key: Key, value: Value)] {
        switch victims.first {
        case nil: return []
        case let only? where victims.count == 1: return removeValue(forKey: only.key).map { [(only.key, $0)] } ?? []
        case .some:
            let keys = Set(victims.map(\.key))
            entries.removeAll { key, _ in keys.contains(key) }
            totalCost -= victims.reduce(.zero) { total, victim in total + victim.value.cost }
            return victims.map { key, entry in (key, entry.value) }
        }
    }
}

extension BoundedCache: Sendable where Key: Sendable, Value: Sendable {}
