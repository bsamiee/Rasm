internal import Containers
internal import CustomDump
internal import PropertyBased
internal import Testing

// --- [FIXTURES] ------------------------------------------------------------------------

private enum Operation: Sendable {
    case insert(key: Int, cost: Int)
    case read(key: Int)
    case remove(key: Int)
    case removeCosts(above: Int)
}

private struct Item: Equatable, Sendable {
    let cost: Int

    var isPinned: Bool { cost == 7 }
}

private struct Model {
    let capacity: Int?
    let costLimit: Int?
    var entries: [(key: Int, item: Item)] = []

    var cost: Int { entries.reduce(0) { total, entry in total + entry.item.cost } }

    mutating func insert(_ item: Item, forKey key: Int) -> [Int] {
        entries = entries.filter { entry in entry.key != key } + [(key, item)]
        let kept = entries
        let unpinned = kept.filter { entry in !entry.item.isPinned }.map(\.key)
        let fitting = (0...unpinned.count).lazy.map { count in unpinned.prefix(count) }.first { victims in
            entries = kept.filter { entry in !victims.contains(entry.key) }
            return capacity.map { limit in entries.count > limit } != true && costLimit.map { limit in cost > limit } != true
        }
        let evicted = Array(fitting ?? unpinned[...])
        switch evicted.last {
        case key:
            entries = kept.filter { entry in entry.key != key }
            return [key]
        default: return evicted
        }
    }

    mutating func read(_ key: Int) -> Item? {
        let found = entries.filter { entry in entry.key == key }
        entries = entries.filter { entry in entry.key != key } + found
        return found.first?.item
    }

    mutating func removeAll(where predicate: (Item) -> Bool) -> [Int] {
        let removed = entries.filter { entry in predicate(entry.item) }.map(\.key)
        entries.removeAll { entry in predicate(entry.item) }
        return removed
    }
}

private let operations = Gen.oneOf(
    zip(Gen.int(in: 0...6), Gen.int(in: 0...12)).map { key, cost in Operation.insert(key: key, cost: cost) }, Gen.int(in: 0...6).map { key in Operation.read(key: key) },
    Gen.int(in: 0...6).map { key in Operation.remove(key: key) }, Gen.int(in: 6...12).map { cost in Operation.removeCosts(above: cost) }
).array(of: 0...40)

// --- [TESTS] ---------------------------------------------------------------------------

struct BoundedCacheTests {
    @Test(arguments: [(3, nil), (4, 15), (100, 20), (nil, 15), (nil, nil)] as [(Int?, Int?)]) func keepsTheEntriesALeastRecentlyUsedListKeeps(capacity: Int?, costLimit: Int?) async {
        await propertyCheck(
            input: operations,
            perform: { operations in
                var model = Model(capacity: capacity, costLimit: costLimit)
                var cache = BoundedCache<Int, Item>(capacity: capacity, costLimit: costLimit) { _, item in (cost: item.cost, pinned: item.isPinned) }
                operations.forEach { operation in
                    switch operation {
                    case .insert(let key, let cost): expectNoDifference(cache.insert(Item(cost: cost), forKey: key).map(\.key), model.insert(Item(cost: cost), forKey: key))
                    case .read(let key): expectNoDifference(cache[key], model.read(key))
                    case .remove(let key):
                        let expected = model.entries.first { entry in entry.key == key }?.item
                        model.entries.removeAll { entry in entry.key == key }
                        expectNoDifference(cache.removeValue(forKey: key), expected)
                    case .removeCosts(let limit): expectNoDifference(cache.removeAll { _, item in item.cost > limit }.map(\.key).sorted(), model.removeAll { item in item.cost > limit }.sorted())
                    }
                    expectNoDifference(cache.count, model.entries.count)
                    expectNoDifference(cache.totalCost, model.cost)
                }
            }, sourceLocation: #Testing::sourceLocation)
    }

    @Test func buildsAMissingValueOnceAndKeepsNoneAfterAFailure() {
        struct Refusal: Error, Equatable {}
        var cache = BoundedCache<String, Int>(capacity: 2)
        var builds = 0
        let build = { () throws(Refusal) -> Int in
            builds += 1
            return switch builds {
            case 1: throw Refusal()
            default: builds
            }
        }
        expectNoDifference(#expect(throws: Refusal.self) { try cache.value(forKey: "a", orInsert: build) }, Refusal())
        expectNoDifference(cache["a"], nil)
        expectNoDifference(Result { () throws(Refusal) in try [cache.value(forKey: "a", orInsert: build), cache.value(forKey: "a", orInsert: build)] }, .success([2, 2]))
    }

    @Test func sumsCostsNoIntegerHolds() {
        var cache = BoundedCache<String, Int>(costLimit: .max) { _, cost in (cost: cost, pinned: false) }
        expectNoDifference(cache.insert(.max, forKey: "a").map(\.key), [])
        expectNoDifference(cache.insert(.max, forKey: "b").map(\.key), ["a"])
        expectNoDifference(cache.totalCost, .max)
        var unlimited = BoundedCache<String, Int> { _, cost in (cost: cost, pinned: false) }
        (unlimited["a"], unlimited["b"]) = (.max, .max)
        expectNoDifference([unlimited.count, unlimited.totalCost], [2, .max])
    }

    @Test func aPeekLeavesTheOrderOfUse() {
        var cache = BoundedCache<String, Int>(capacity: 2)
        (cache["a"], cache["b"]) = (1, 2)
        expectNoDifference(cache.peek("a"), 1)
        expectNoDifference(cache.insert(3, forKey: "c").map(\.key), ["a"])
    }
}
