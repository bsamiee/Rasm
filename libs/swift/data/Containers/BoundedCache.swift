private import OrderedCollections

// --- [TYPES] ---------------------------------------------------------------------------

public struct BoundedCache<Key: Hashable, Value> {
    private var countLimit: Int?
    public let costLimit: Int?
    private let policy: (@Sendable (Key, Value) -> (cost: Int, pinned: Bool))?

    private var entries: OrderedDictionary<Key, Value> = [:]
    private var links = [(older: 0, newer: 0, cost: 0)]

    private var cost: Int128 = 0
    private var pinnedCost: Int128 = 0

    public init(capacity: Int? = nil, costLimit: Int? = nil, policy: (@Sendable (Key, Value) -> (cost: Int, pinned: Bool))? = nil) {
        self.costLimit = costLimit.map { max(0, $0) }
        self.policy = policy
        self.capacity = capacity
    }

    public var capacity: Int? {
        get { countLimit }
        set {
            switch newValue.map({ max(0, $0) }) {
            case countLimit: break
            case let limit:
                countLimit = limit
                trim { _ in }
            }
        }
    }

    public var count: Int { entries.count }
    public var isEmpty: Bool { entries.isEmpty }
    public var keys: [Key] { entries.keys.elements }
    public var totalCost: Int { Int(clamping: cost) }

    public subscript(key: Key) -> Value? {
        mutating get {
            entries.index(forKey: key).map { index in
                promote(index + 1)
                return entries.values[index]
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
            defer { value.map { updated in _ = admit(updated, forKey: key, replacing: nil) } }
            yield &value
        }
    }

    // --- [LOOKUPS]

    public func peek(_ key: Key) -> Value? { entries[key] }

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
        admit(value, forKey: key, replacing: entries.index(forKey: key))
    }

    private mutating func admit(_ value: Value, forKey key: Key, replacing: Int?) -> (displaced: [(key: Key, value: Value)], absent: ArraySlice<(key: Key, value: Value)>) {
        var displaced = replacing.map { [remove(at: $0)] } ?? []
        let (stated, isPinned) = policy?(key, value) ?? (cost: 1, pinned: false)
        let charge = max(0, stated)
        let node = links.endIndex
        switch (key, isPinned) {
        case (key, true):
            pinnedCost += Int128(charge)
            links.append((node, node, charge))
        case (key, false) where (count < (countLimit ?? .max) || links[0].newer != 0) && !exceedsLimit(pinnedCost + Int128(charge)):
            links.append((links[0].older, 0, charge))
            link(node)
        default:
            displaced.append((key, value))
            return (displaced, displaced[...])
        }

        entries.updateValue(value, forKey: key)
        cost += Int128(charge)

        let firstAbsent = displaced.endIndex
        trim { displaced.append($0) }
        return (displaced, displaced[firstAbsent...])
    }

    private mutating func trim(_ evict: ((key: Key, value: Value)) -> Void) { while links[0].newer != 0, count > (countLimit ?? .max) || exceedsLimit(cost) { evict(remove(at: links[0].newer - 1)) } }

    private func exceedsLimit(_ cost: Int128) -> Bool { costLimit.map { cost > $0 } ?? false }

    @discardableResult public mutating func removeValue(forKey key: Key) -> Value? { entries.index(forKey: key).map { remove(at: $0).value } }

    private mutating func remove(at index: Int) -> (key: Key, value: Value) {
        let node = index + 1
        let charge = Int128(links[node].cost)
        cost -= charge
        pinnedCost -= links[node].newer == node ? charge : 0
        unlink(node)
        entries.swapAt(index, entries.count - 1)
        let tail = links.removeLast()
        switch node {
        case links.endIndex: break
        case _ where tail.newer == links.endIndex: links[node] = (node, node, tail.cost)
        default:
            links[node] = tail
            link(node)
        }
        return entries.removeLast()
    }

    @discardableResult public mutating func removeAll(where predicate: (Key, Value) -> Bool) -> [(key: Key, value: Value)] {
        let removed = entries.elements.filter { predicate($0.key, $0.value) }
        removed.forEach { entry in removeValue(forKey: entry.key) }
        return removed
    }

    public mutating func removeAll() { self = Self(capacity: capacity, costLimit: costLimit, policy: policy) }

    // --- [ORDER_OF_USE]

    private mutating func promote(_ node: Int) {
        switch links[node].newer {
        case 0, node: break
        default:
            unlink(node)
            (links[node].older, links[node].newer) = (links[0].older, 0)
            link(node)
        }
    }

    private mutating func unlink(_ node: Int) {
        let (older, newer, _) = links[node]
        (links[older].newer, links[newer].older) = (newer, older)
    }

    private mutating func link(_ node: Int) {
        let (older, newer, _) = links[node]
        (links[older].newer, links[newer].older) = (node, node)
    }
}

extension BoundedCache: Sendable where Key: Sendable, Value: Sendable {}
