private import OrderedCollections

// --- [TYPES] ---------------------------------------------------------------------------

public struct BoundedCache<Key: Hashable, Value> {
    private var countLimit: Int?
    public private(set) var costLimit: Int?
    private let policy: (@Sendable (Key, Value) -> (cost: Int, pinned: Bool))?

    private var entries: OrderedDictionary<Key, Value> = [:]
    private var links = [(older: 0, newer: 0, cost: 0)]
    private var costs = (total: Int128.zero, pinned: Int128.zero)

    public init(capacity: Int? = nil, costLimit: Int? = nil, policy: (@Sendable (Key, Value) -> (cost: Int, pinned: Bool))? = nil) {
        (countLimit, self.costLimit, self.policy) = (Self.limit(capacity), Self.limit(costLimit), policy)
    }

    private static func limit(_ value: Int?) -> Int? { value.map { max(0, $0) } }

    public var capacity: Int? {
        get { countLimit }
        set {
            countLimit = Self.limit(newValue)
            trim(to: countLimit ?? .max) { _ in }
        }
    }

    public var count: Int { entries.count }
    public var isEmpty: Bool { entries.isEmpty }
    public var keys: [Key] { entries.keys.elements }
    public var elements: some RandomAccessCollection<(key: Key, value: Value)> { entries.elements }
    public var totalCost: Int { Int(clamping: costs.total) }

    public subscript(key: Key) -> Value? {
        mutating get {
            entries.index(forKey: key).map { index in
                promote(index + 1)
                return entries.values[index]
            }
        }
        set { assign(newValue, forKey: key, replacing: entries.index(forKey: key)) }
        _modify {
            var value = removeValue(forKey: key)
            defer { assign(value, forKey: key) }
            yield &value
        }
    }

    public func peek(_ key: Key) -> Value? { entries[key] }

    public mutating func value<Failure: Error>(forKey key: Key, orInsert make: () throws(Failure) -> Value) throws(Failure) -> Value { try resolve(forKey: key, orInsert: make).value }

    public mutating func resolve<Failure: Error>(forKey key: Key, orInsert make: () throws(Failure) -> Value) throws(Failure) -> (value: Value, displaced: [(key: Key, value: Value)]) {
        switch self[key] {
        case let held?: return (held, [])
        case nil:
            let made = try make()
            var displaced: [(key: Key, value: Value)] = []
            assign(made, forKey: key) { displaced.append($0) }
            return (made, displaced)
        }
    }

    // --- [ADMISSION] -------------------------------------------------------------------

    @discardableResult public mutating func insert(_ value: Value, forKey key: Key) -> (displaced: [(key: Key, value: Value)], absent: ArraySlice<(key: Key, value: Value)>) {
        var displaced: [(key: Key, value: Value)] = []
        let replaced = assign(value, forKey: key, replacing: entries.index(forKey: key)) { displaced.append($0) }
        return (displaced, replaced ? displaced.dropFirst() : displaced[...])
    }

    @discardableResult private mutating func assign(_ proposed: Value?, forKey key: Key, replacing index: Int? = nil, _ displace: ((key: Key, value: Value)) -> Void = { _ in }) -> Bool {
        let value: Value
        switch (proposed, index) {
        case (let item?, _): value = item
        case (nil, let index?):
            displace(remove(at: index))
            return false
        case (nil, nil): return false
        }
        let (stated, pinned) = policy?(key, value) ?? (cost: 1, pinned: false)
        let cost = max(0, stated)
        let limit = (countLimit ?? .max) - (index == nil ? 1 : 0)
        let kept = index.map { costs(removing: $0 + 1) } ?? costs
        let incoming = Int128(cost)
        let hasRoom = pinned || ((count <= limit || links[0].newer != 0) && fits(kept.pinned + incoming))
        let updated = (total: kept.total + incoming, pinned: pinned ? kept.pinned + incoming : kept.pinned)
        switch (index, key) {
        case (let index?, _) where hasRoom:
            displace(entries.replaceElement(at: index, withKey: key, value: value))
            links[index + 1].cost = cost
            promote(index + 1, pinned: pinned)
            costs = updated
            trim(to: limit, displace)
            return true
        case (nil, key) where hasRoom:
            costs = updated
            trim(to: limit, displace)
            let node = links.endIndex
            entries.updateValue(value, forKey: key)
            links.append((node, node, cost))
            promote(node, pinned: pinned)
            return false
        case (let index?, _): displace(remove(at: index))
        case (nil, _): break
        }
        displace((key: key, value: value))
        return false
    }

    @discardableResult public mutating func resize(capacity: Int?, costLimit: Int?) -> [(key: Key, value: Value)] {
        (countLimit, self.costLimit) = (Self.limit(capacity), Self.limit(costLimit))
        var displaced: [(key: Key, value: Value)] = []
        trim(to: countLimit ?? .max) { displaced.append($0) }
        return displaced
    }

    private mutating func trim(to limit: Int, _ evict: ((key: Key, value: Value)) -> Void) { while links[0].newer != 0, count > limit || !fits(costs.total) { evict(remove(at: links[0].newer - 1)) } }

    private func fits(_ cost: Int128) -> Bool { costLimit.map { cost <= $0 } ?? true }

    private func costs(removing node: Int) -> (total: Int128, pinned: Int128) {
        let charge = Int128(links[node].cost)
        return (costs.total - charge, links[node].newer == node ? costs.pinned - charge : costs.pinned)
    }

    // --- [REMOVAL] ---------------------------------------------------------------------

    @discardableResult public mutating func removeValue(forKey key: Key) -> Value? { removeEntry(forKey: key).map(\.value) }

    @discardableResult public mutating func removeEntry(forKey key: Key) -> (key: Key, value: Value)? { entries.index(forKey: key).map { remove(at: $0) } }

    private mutating func remove(at index: Int) -> (key: Key, value: Value) {
        let node = index + 1
        costs = costs(removing: node)
        join(links[node].older, links[node].newer)
        entries.swapAt(index, entries.count - 1)
        let tail = links.removeLast()
        switch node {
        case links.endIndex: break
        case _ where tail.newer == links.endIndex: links[node] = (node, node, tail.cost)
        default:
            links[node] = tail
            (links[tail.older].newer, links[tail.newer].older) = (node, node)
        }
        return entries.removeLast()
    }

    @discardableResult public mutating func removeAll<Failure: Error>(where predicate: (Key, Value) throws(Failure) -> Bool) throws(Failure) -> [(key: Key, value: Value)] {
        let selected = try entries.elements.indices.filter { index throws(Failure) in try predicate(entries.keys[index], entries.values[index]) }
        let last = count - 1
        return switch selected.count {
        case count where !isEmpty: Array(takeAll().elements)
        default: selected.map { original in remove(at: original < count ? original : selected[last - original]) }
        }
    }

    public mutating func removeAll() { _ = takeAll() }

    public mutating func takeAll() -> Self { exchange(&self, with: Self(capacity: capacity, costLimit: costLimit, policy: policy)) }

    // --- [ORDER_OF_USE] ----------------------------------------------------------------

    private mutating func promote(_ node: Int, pinned: Bool? = nil) {
        let (older, newer, _) = links[node]
        let (previous, next) = (pinned ?? (newer == node)) ? (node, node) : (links[0].older, 0)
        switch newer {
        case next: return
        case node: break
        default: join(older, newer)
        }
        join(previous, node)
        join(node, next)
    }

    private mutating func join(_ older: Int, _ newer: Int) { (links[older].newer, links[newer].older) = (newer, older) }
}

extension BoundedCache: Sendable where Key: Sendable, Value: Sendable {}
