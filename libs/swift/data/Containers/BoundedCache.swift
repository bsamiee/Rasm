internal import Algorithms

// --- [TYPES] ---------------------------------------------------------------------------

private struct Entry<Value> {
    let value: Value
    let cost: Int
    let pinned: Bool
    var used: Int
}

extension Entry: Sendable where Value: Sendable {}

public struct BoundedCache<Key: Hashable, Value> {
    public let capacity: Int
    public let costLimit: Int?
    private let policy: (@Sendable (Key, Value) -> (cost: Int, pinned: Bool))?
    private var entries: [Key: Entry<Value>] = [:]
    private var uses = 0
    public private(set) var totalCost = 0

    public init(capacity: Int, costLimit: Int? = nil, policy: (@Sendable (Key, Value) -> (cost: Int, pinned: Bool))? = nil) {
        self.capacity = max(1, capacity)
        self.costLimit = costLimit.map { max(0, $0) }
        self.policy = policy
    }

    public var count: Int { entries.count }
    public var isEmpty: Bool { entries.isEmpty }

    // --- [LOOKUPS]

    public subscript(key: Key) -> Value? {
        get { entries[key]?.value }
        set {
            switch newValue {
            case let value?: insert(value, forKey: key)
            case nil: removeValue(forKey: key)
            }
        }
    }

    public mutating func value(forKey key: Key) -> Value? {
        uses += 1
        return entries.index(forKey: key).map { index in
            entries.values[index].used = uses
            return entries.values[index].value
        }
    }

    public mutating func value<Failure: Error>(forKey key: Key, orInsert make: () throws(Failure) -> Value) throws(Failure) -> Value {
        switch value(forKey: key) {
        case let held?: return held
        case nil:
            let made = try make()
            insert(made, forKey: key)
            return made
        }
    }

    // --- [MUTATIONS]

    @discardableResult public mutating func insert(_ value: Value, forKey key: Key) -> [(key: Key, value: Value)] {
        let (cost, pinned) = policy?(key, value) ?? (cost: 1, pinned: false)
        uses += 1
        let entry = Entry(value: value, cost: min(max(0, cost), .max / (capacity + 1)), pinned: pinned, used: uses)
        totalCost += entry.cost - (entries.updateValue(entry, forKey: key)?.cost ?? 0)
        let victims = victims()
        return (victims.last?.key == key ? victims.suffix(1) : victims[...]).compactMap { victim in removeValue(forKey: victim.key).map { (victim.key, $0) } }
    }

    @discardableResult public mutating func removeValue(forKey key: Key) -> Value? {
        entries.removeValue(forKey: key).map { entry in
            totalCost -= entry.cost
            return entry.value
        }
    }

    @discardableResult public mutating func removeAll(where predicate: (Key, Value) -> Bool) -> [(key: Key, value: Value)] {
        entries.filter { predicate($0.key, $0.value.value) }.sorted { $0.value.used < $1.value.used }.compactMap { key, _ in removeValue(forKey: key).map { (key, $0) } }
    }

    public mutating func removeAll() { (entries, totalCost) = ([:], 0) }

    private func victims() -> [Dictionary<Key, Entry<Value>>.Element] {
        let (excess, excessCost) = (max(0, entries.count - capacity), costLimit.map { max(0, totalCost - $0) } ?? 0)
        let candidates = excess == 0 && excessCost == 0 ? [:] : entries.filter { !$0.value.pinned }
        let oldest = candidates.min(count: excessCost > 0 ? candidates.count : excess) { $0.value.used < $1.value.used }
        let freed = oldest.reductions(0) { cost, victim in cost + victim.value.cost }
        return Array(oldest.prefix(max(excess, freed.partitioningIndex { $0 >= excessCost })))
    }
}

extension BoundedCache: Sendable where Key: Sendable, Value: Sendable {}
