internal import OrderedCollections

// --- [MODELS] --------------------------------------------------------------------------

public struct BoundedCache<Key: Hashable, Value> {
    // --- [STATE]

    public let capacity: Int
    private var entries: OrderedDictionary<Key, Value> = [:]

    public init(capacity: Int) { self.capacity = max(1, capacity) }

    // --- [ENTRIES]

    public var count: Int { entries.count }

    public subscript(key: Key) -> Value? {
        get { entries[key] }
        set {
            entries.removeValue(forKey: key)
            guard let newValue else { return }
            if entries.count >= capacity { entries.removeFirst() }
            entries[key] = newValue
        }
    }

    public mutating func touch(_ key: Key) -> Value? {
        guard let index = entries.index(forKey: key) else { return nil }
        entries.moveSubrange(index...index, to: entries.count)
        return entries.values.last
    }

    public mutating func removeAll() { entries.removeAll() }
}

extension BoundedCache: Sendable where Key: Sendable, Value: Sendable {}
