public import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

private struct Slot<Key, Value> {
    var entry: (key: Key, value: Value, cost: Int, isPinned: Bool)?
    var older: Int
    var newer: Int
}

extension Slot: Sendable where Key: Sendable, Value: Sendable {}

public struct BoundedCache<Key: Hashable, Value> {
    private enum Ring: Int, CaseIterable {
        case evictable
        case pinned
    }

    public let capacity: Int?
    public let costLimit: Int?
    private let policy: (@Sendable (Key, Value) -> (cost: Int, pinned: Bool))?
    private var indices: [Key: Int] = [:]
    private var slots = Ring.allCases.map { ring in Slot<Key, Value>(entry: nil, older: ring.rawValue, newer: ring.rawValue) }
    private var cost: Int128 = 0
    private var pinnedCost: Int128 = 0

    public init(capacity: Int? = nil, costLimit: Int? = nil, policy: (@Sendable (Key, Value) -> (cost: Int, pinned: Bool))? = nil) {
        self.capacity = capacity.map { max(1, $0) }
        self.costLimit = costLimit.map { max(0, $0) }
        self.policy = policy
    }

    public var count: Int { indices.count }
    public var isEmpty: Bool { indices.isEmpty }
    public var totalCost: Int { Int(clamping: cost) }

    // --- [LOOKUPS]

    public subscript(key: Key) -> Value? {
        mutating get {
            indices[key].flatMap { index in
                unlink(index)
                link(index)
                return slots[index].entry?.value
            }
        }
        set {
            switch newValue {
            case let value?: insert(value, forKey: key)
            case nil: removeValue(forKey: key)
            }
        }
    }

    public func peek(_ key: Key) -> Value? { indices[key].flatMap { index in slots[index].entry?.value } }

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
        let cost = max(0, stated)
        removeValue(forKey: key)
        slots.append(Slot(entry: (key, value, cost, isPinned), older: 0, newer: 0))
        indices[key] = slots.endIndex - 1
        link(slots.endIndex - 1)
        charge(slots.endIndex - 1, 1)
        let victims = !isPinned && exceedsLimit(pinnedCost + Int128(cost)) ? [key] : excess
        return victims.compactMap { victim in removeValue(forKey: victim).map { value in (victim, value) } }
    }

    @discardableResult public mutating func removeValue(forKey key: Key) -> Value? {
        indices.removeValue(forKey: key).flatMap { index in
            unlink(index)
            charge(index, -1)
            slots.swapAt(index, slots.endIndex - 1)
            let removed = slots.removeLast()
            switch index {
            case slots.endIndex: ()
            default:
                (slots[slots[index].older].newer, slots[slots[index].newer].older) = (index, index)
                slots[index].entry.map { moved in indices[moved.key] = index }
            }
            return removed.entry?.value
        }
    }

    @discardableResult public mutating func removeAll(where predicate: (Key, Value) -> Bool) -> [(key: Key, value: Value)] {
        slots.compactMap(\.entry).filter { entry in predicate(entry.key, entry.value) }.compactMap { entry in removeValue(forKey: entry.key).map { value in (entry.key, value) } }
    }

    public mutating func removeAll() { self = Self(capacity: capacity, costLimit: costLimit, policy: policy) }

    private func exceedsLimit(_ cost: Int128) -> Bool { costLimit.map { limit in cost > Int128(limit) } == true }

    private var excess: [Key] {
        Array(
            sequence(state: (index: slots[Ring.evictable.rawValue].newer, count: count, cost: cost)) { rest in
                let isOver = capacity.map { limit in rest.count > limit } == true || exceedsLimit(rest.cost)
                return (isOver ? slots[rest.index].entry : nil).map { oldest in
                    rest = (slots[rest.index].newer, rest.count - 1, rest.cost - Int128(oldest.cost))
                    return oldest.key
                }
            })
    }

    private mutating func charge(_ index: Int, _ sign: Int) {
        slots[index].entry.map { entry in
            let change = Int128(sign) * Int128(entry.cost)
            (cost, pinnedCost) = (cost + change, pinnedCost + (entry.isPinned ? change : 0))
        }
    }

    // --- [ORDER_OF_USE]

    private mutating func link(_ index: Int) {
        let ring: Ring = slots[index].entry?.isPinned == true ? .pinned : .evictable
        let newest = slots[ring.rawValue].older
        (slots[index].older, slots[index].newer) = (newest, ring.rawValue)
        slots[newest].newer = index
        slots[ring.rawValue].older = index
    }

    private mutating func unlink(_ index: Int) {
        let (older, newer) = (slots[index].older, slots[index].newer)
        slots[older].newer = newer
        slots[newer].older = older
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
