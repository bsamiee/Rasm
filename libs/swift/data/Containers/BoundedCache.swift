// --- [TYPES] ---------------------------------------------------------------------------

public struct BoundedCache<Key: Hashable, Value> {
    public let capacity: Int?
    public let costLimit: Int?
    private let policy: (@Sendable (Key, Value) -> (cost: Int, pinned: Bool))?

    private var indices: [Key: Int] = [:]
    private var entries: [(key: Key, value: Value, cost: Int)] = []
    private var links = [(older: 0, newer: 0)]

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

    public subscript(key: Key) -> Value? {
        mutating get { indices[key].map { index in entries[promote(index)].value } }
        set {
            switch newValue {
            case let value?: insert(value, forKey: key)
            case nil: removeValue(forKey: key)
            }
        }
        _modify {
            var value = removeValue(forKey: key)
            defer { value.map { updated in _ = admit(updated, forKey: key, replacing: nil) } }
            yield &value
        }
    }

    // --- [LOOKUPS]

    public func peek(_ key: Key) -> Value? { indices[key].map { index in entries[index].value } }

    public mutating func value<Failure: Error>(forKey key: Key, orInsert make: () throws(Failure) -> Value) throws(Failure) -> Value { try resolve(forKey: key, orInsert: make).value }

    package mutating func resolve<Failure: Error>(forKey key: Key, orInsert make: () throws(Failure) -> Value) throws(Failure) -> (value: Value, displaced: [(key: Key, value: Value)]) {
        switch self[key] {
        case let held?: return (held, [])
        case nil:
            let made = try make()
            return (made, admit(made, forKey: key, replacing: nil).displaced)
        }
    }

    // --- [MUTATIONS]

    @discardableResult public mutating func insert(_ value: Value, forKey key: Key) -> (displaced: [(key: Key, value: Value)], absent: ArraySlice<(key: Key, value: Value)>) {
        let replacing = indices.removeValue(forKey: key)
        return admit(value, forKey: key, replacing: replacing)
    }

    private mutating func admit(_ value: Value, forKey key: Key, replacing: Int?) -> (displaced: [(key: Key, value: Value)], absent: ArraySlice<(key: Key, value: Value)>) {
        var displaced = replacing.map { [remove(at: $0)] } ?? []
        let (stated, isPinned) = policy?(key, value) ?? (cost: 1, pinned: false)
        let candidate = (key: key, value: value, cost: max(0, stated))
        let charge = Int128(candidate.cost)
        let countLimit = capacity ?? .max
        let node = links.endIndex
        let neighbors: (older: Int, newer: Int)
        switch candidate.key {
        case key where isPinned || ((count < countLimit || links[0].newer != 0) && !exceedsLimit(pinnedCost + charge)):
            neighbors = isPinned ? (node, node) : link(node)
            pinnedCost += isPinned ? charge : 0
        default:
            displaced.append((key, value))
            return (displaced, displaced[...])
        }

        indices[key] = entries.endIndex
        entries.append(candidate)
        links.append(neighbors)
        cost += charge

        let firstAbsent = displaced.endIndex
        while links[0].newer != 0, count > countLimit || exceedsLimit(cost) {
            let index = links[0].newer - 1
            indices[entries[index].key] = nil
            displaced.append(remove(at: index))
        }
        return (displaced, displaced[firstAbsent...])
    }

    private func exceedsLimit(_ cost: Int128) -> Bool { costLimit.map { cost > $0 } ?? false }

    @discardableResult public mutating func removeValue(forKey key: Key) -> Value? { indices.removeValue(forKey: key).map { remove(at: $0).value } }

    private mutating func remove(at index: Int) -> (key: Key, value: Value) {
        let node = index + 1
        let (older, newer) = links[node]
        let charge = Int128(entries[index].cost)
        cost -= charge
        switch newer {
        case node: pinnedCost -= charge
        default: connect(older, to: newer)
        }
        let tail = links.removeLast()
        var removed = entries.removeLast()
        switch index {
        case entries.endIndex: break
        default:
            swap(&entries[index], &removed)
            links[node] = tail.newer == links.endIndex ? (node, node) : link(node, between: tail)
            indices[entries[index].key] = index
        }
        return (removed.key, removed.value)
    }

    @discardableResult public mutating func removeAll(where predicate: (Key, Value) -> Bool) -> [(key: Key, value: Value)] {
        let removed = entries.compactMap { entry in predicate(entry.key, entry.value) ? (key: entry.key, value: entry.value) : nil }
        removed.forEach { entry in removeValue(forKey: entry.key) }
        return removed
    }

    public mutating func removeAll() { self = Self(capacity: capacity, costLimit: costLimit, policy: policy) }

    // --- [ORDER_OF_USE]

    private mutating func promote(_ index: Int) -> Int {
        let node = index + 1
        let (older, newer) = links[node]
        switch newer {
        case 0, node: break
        default:
            connect(older, to: newer)
            links[node] = link(node)
        }
        return index
    }

    private mutating func connect(_ older: Int, to newer: Int) { (links[older].newer, links[newer].older) = (newer, older) }

    private mutating func link(_ node: Int, between neighbors: (older: Int, newer: Int)? = nil) -> (older: Int, newer: Int) {
        let (older, newer) = neighbors ?? (links[0].older, 0)
        (links[older].newer, links[newer].older) = (node, node)
        return (older, newer)
    }
}

extension BoundedCache: Sendable where Key: Sendable, Value: Sendable {}
