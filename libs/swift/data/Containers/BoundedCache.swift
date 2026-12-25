public import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

public struct BoundedCache<Key: Hashable, Value> {
    private enum Ring: Int, CaseIterable {
        case evictable
        case pinned
    }

    public let capacity: Int?
    public let costLimit: Int?
    private let policy: (@Sendable (Key, Value) -> (cost: Int, pinned: Bool))?
    private var indices: [Key: Int] = [:]
    private var entries: [(key: Key, value: Value, cost: Int128, ring: Ring)] = []
    private var links = Ring.allCases.map { ring in (older: ring.rawValue, newer: ring.rawValue) }
    private var cost: Int128 = 0
    private var pinnedCost: Int128 = 0

    public init(capacity: Int? = nil, costLimit: Int? = nil, policy: (@Sendable (Key, Value) -> (cost: Int, pinned: Bool))? = nil) {
        self.capacity = capacity.map { max(0, $0) }
        self.costLimit = costLimit.map { max(0, $0) }
        self.policy = policy
    }

    public var count: Int { indices.count }
    public var isEmpty: Bool { indices.isEmpty }
    public var keys: [Key] { entries.map(\.key) }
    public var totalCost: Int { Int(clamping: cost) }

    // --- [LOOKUPS]

    public subscript(key: Key) -> Value? {
        mutating get {
            indices[key].map { index in
                unlink(index)
                link(index)
                return entries[index].value
            }
        }
        set {
            switch newValue {
            case let value?: insert(value, forKey: key)
            case nil: removeValue(forKey: key)
            }
        }
        _modify {
            var value = removeValue(forKey: key)
            defer { self[key] = value }
            yield &value
        }
    }

    public func peek(_ key: Key) -> Value? { indices[key].map { index in entries[index].value } }

    public mutating func value<Failure: Error>(forKey key: Key, orInsert make: () throws(Failure) -> Value) throws(Failure) -> Value {
        switch self[key] {
        case let held?: return held
        case nil:
            let made = try make()
            insert(made, forKey: key)
            return made
        }
    }

    // --- [MUTATIONS]

    @discardableResult public mutating func insert(_ value: Value, forKey key: Key) -> [(key: Key, value: Value)] {
        let (stated, isPinned) = policy?(key, value) ?? (cost: 1, pinned: false)
        let (cost, ring): (Int128, Ring) = (Int128(max(0, stated)), isPinned ? .pinned : .evictable)
        let replaced = removeValue(forKey: key).map { value in [(key: key, value: value)] } ?? []
        let isAdmitted = CollectionOfOne(key).contains(key) && (isPinned || !exceedsLimit(pinnedCost + cost))
        return replaced + (isAdmitted ? admit((key, value, cost, ring)) : [(key, value)])
    }

    private mutating func admit(_ entry: (key: Key, value: Value, cost: Int128, ring: Ring)) -> [(key: Key, value: Value)] {
        indices[entry.key] = entries.endIndex
        entries.append(entry)
        links.append((older: 0, newer: 0))
        link(entries.endIndex - 1)
        charge(entry.cost, to: entry.ring)
        return excess.compactMap { victim in removeValue(forKey: victim).map { value in (victim, value) } }
    }

    @discardableResult public mutating func removeValue(forKey key: Key) -> Value? {
        indices[key].map { index in
            unlink(index)
            charge(-entries[index].cost, to: entries[index].ring)
            relink(entries.endIndex - 1, as: index)
            indices[entries[entries.endIndex - 1].key] = index
            indices[key] = nil
            entries.swapAt(index, entries.endIndex - 1)
            links.removeLast()
            return entries.removeLast().value
        }
    }

    @discardableResult public mutating func removeAll(where predicate: (Key, Value) -> Bool) -> [(key: Key, value: Value)] {
        entries.filter { entry in predicate(entry.key, entry.value) }.compactMap { entry in removeValue(forKey: entry.key).map { value in (entry.key, value) } }
    }

    public mutating func removeAll() { self = Self(capacity: capacity, costLimit: costLimit, policy: policy) }

    private func exceedsLimit(_ cost: Int128) -> Bool { costLimit.map { limit in cost > Int128(limit) } == true }

    private var excess: [Key] {
        Array(
            sequence(state: (node: links[Ring.evictable.rawValue].newer, count: count, cost: cost)) { rest in
                let isOver = capacity.map { limit in rest.count > limit } == true || exceedsLimit(rest.cost)
                return (isOver && rest.node != Ring.evictable.rawValue ? entries[rest.node - Ring.allCases.count] : nil).map { oldest in
                    rest = (links[rest.node].newer, rest.count - 1, rest.cost - oldest.cost)
                    return oldest.key
                }
            })
    }

    private mutating func charge(_ change: Int128, to ring: Ring) { (cost, pinnedCost) = (cost + change, pinnedCost + (ring == .pinned ? change : 0)) }

    // --- [ORDER_OF_USE]

    private mutating func link(_ index: Int) {
        let (node, ring) = (index + Ring.allCases.count, entries[index].ring.rawValue)
        links[node] = (links[ring].older, ring)
        (links[links[ring].older].newer, links[ring].older) = (node, node)
    }

    private mutating func unlink(_ index: Int) {
        let node = index + Ring.allCases.count
        let (older, newer) = links[node]
        (links[older].newer, links[newer].older) = (newer, older)
        links[node] = (node, node)
    }

    private mutating func relink(_ index: Int, as free: Int) {
        let (moved, node) = (links[index + Ring.allCases.count], free + Ring.allCases.count)
        links[node] = moved
        (links[moved.older].newer, links[moved.newer].older) = (node, node)
    }
}

extension BoundedCache: Sendable where Key: Sendable, Value: Sendable {}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Mutex {
    public borrowing func value<Key: Sendable, Entry: Sendable, Failure: Error>(forKey key: Key, orInsert make: () throws(Failure) -> Entry) throws(Failure) -> Entry
    where Value == BoundedCache<Key, Entry> {
        switch withLock({ cache in cache[key] }) {
        case let held?: return held
        case nil:
            let made = try make()
            withLock { cache in _ = cache.insert(made, forKey: key) }
            return made
        }
    }
}
