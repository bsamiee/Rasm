internal import OrderedCollections

// --- [MODELS] --------------------------------------------------------------------------

private struct CacheEntry<Value> {
    let value: Value
    let cost: UInt128
    let pinned: Bool
}

extension CacheEntry: Sendable where Value: Sendable {}

public struct BoundedCache<Key: Hashable, Value> {
    // --- [CONFIGURATION]

    public struct Policy: Sendable {
        public let capacity: Int
        public let costLimit: Int?
        public let entry: (@Sendable (Key, Value) -> (cost: Int, pinned: Bool))?

        public init(capacity: Int, costLimit: Int? = nil, entry: (@Sendable (Key, Value) -> (cost: Int, pinned: Bool))? = nil) {
            self.capacity = max(1, capacity)
            self.costLimit = costLimit.map { max(0, $0) }
            self.entry = entry
        }
    }

    // --- [LIMITS]

    public let capacity: Int
    public let costLimit: Int?
    private let entryPolicy: (@Sendable (Key, Value) -> (cost: Int, pinned: Bool))?

    public init(policy: Policy) {
        capacity = policy.capacity
        costLimit = policy.costLimit
        entryPolicy = policy.entry
    }

    public init(capacity: Int, costLimit: Int? = nil, entryPolicy: (@Sendable (Key, Value) -> (cost: Int, pinned: Bool))? = nil) {
        self.init(policy: Policy(capacity: capacity, costLimit: costLimit, entry: entryPolicy))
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

    public mutating func touch(_ key: Key) -> Value? {
        entries.index(forKey: key).map { index in
            entries.moveSubrange(index...index, to: entries.count)
            return entries.values[entries.count - 1].value
        }
    }

    // --- [MUTATIONS]

    @discardableResult public mutating func insert(_ value: Value, forKey key: Key) -> [(key: Key, value: Value)] {
        let policy = entryPolicy?(key, value) ?? (cost: 1, pinned: false)
        let entry = CacheEntry(value: value, cost: UInt128(clamping: policy.cost), pinned: policy.pinned)
        let (previous, index) = entries.updateValue(entry, forKey: key, insertingAt: entries.count)
        entries.moveSubrange(index...index, to: entries.count)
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
        case let only? where victims.count == 1:
            entries.removeValue(forKey: only.key)
            totalCost -= only.value.cost
            return [(only.key, only.value.value)]
        case .some:
            let keys = Set(victims.map(\.key))
            entries.removeAll { key, _ in keys.contains(key) }
            totalCost -= victims.reduce(.zero) { total, victim in total + victim.value.cost }
            return victims.map { key, entry in (key, entry.value) }
        }
    }
}

extension BoundedCache: Sendable where Key: Sendable, Value: Sendable {}
