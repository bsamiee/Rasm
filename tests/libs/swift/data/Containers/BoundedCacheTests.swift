internal import Containers
internal import CustomDump
internal import PropertyBased
internal import Synchronization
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

private struct Shared {
    private var storage = Storage()

    final class Storage {}

    mutating func isUnique() -> Bool { isKnownUniquelyReferenced(&storage) }
}

private struct Model {
    let capacity: Int?
    let costLimit: Int?
    var entries: [(key: Int, item: Item)] = []

    var cost: Int { entries.reduce(0) { total, entry in total + entry.item.cost } }

    mutating func insert(_ item: Item, forKey key: Int) -> [Int] {
        let replaced = entries.filter { $0.key == key }.map(\.key)
        let kept = entries.filter { $0.key != key } + [(key: key, item: item)]
        let unpinned = kept.filter { !$0.item.isPinned }.map(\.key)
        let fitting = (0...unpinned.count).lazy.map { unpinned.prefix($0) }.first { victims in
            let remaining = kept.filter { !victims.contains($0.key) }
            return remaining.count <= (capacity ?? .max) && remaining.lazy.map(\.item.cost).reduce(0, +) <= (costLimit ?? .max)
        }
        let victims = fitting ?? unpinned[...]
        let evicted = victims.last == key ? [key] : Array(victims)
        entries = kept.filter { !evicted.contains($0.key) }
        return replaced + evicted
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
    zip(Gen.int(in: 0...6), Gen.int(in: 0...12)).map(Operation.insert), Gen.int(in: 0...6).map(Operation.read), Gen.int(in: 0...6).map(Operation.remove), Gen.int(in: 6...12).map(Operation.removeCosts)
).array(of: 0...40)

// --- [TESTS] ---------------------------------------------------------------------------

struct BoundedCacheTests {
    @Test(arguments: [(3, nil), (4, 15), (100, 20), (nil, 15), (nil, nil), (0, nil), (-1, nil)] as [(Int?, Int?)]) func keepsTheEntriesALeastRecentlyUsedListKeeps(
        capacity: Int?, costLimit: Int?
    ) async {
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

    @Test func buildsAMissingValueOnceAndKeepsNoneAfterAFailure() throws {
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
        #expect(throws: Refusal()) { try cache.value(forKey: "a", orInsert: build) }
        expectNoDifference(cache["a"], nil)
        expectNoDifference(try [cache.value(forKey: "a", orInsert: build), cache.value(forKey: "a", orInsert: build)], [2, 2])
        let shared = Mutex(BoundedCache<String, Int>(capacity: 2))
        let held = shared.value(forKey: "a") {
            expectNoDifference(shared.value(forKey: "a") { 3 }, 3)
            return 4
        }
        expectNoDifference(held, 3)
        expectNoDifference(shared.withLock { $0.peek("a") }, 3)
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

    @Test func countsANegativeCostOrLimitAsNone() {
        var cache = BoundedCache<String, Int>(costLimit: -5) { _, cost in (cost: cost, pinned: false) }
        cache["free"] = -3
        expectNoDifference(cache.insert(1, forKey: "dear").map(\.key), ["dear"])
        expectNoDifference([cache.count, cache.totalCost], [1, 0])
    }

    @Test func holdsNothingUnderAKeyItCannotFindAgain() {
        var cache = BoundedCache<Double, Int>(capacity: 2)
        expectNoDifference((0..<5).flatMap { value in cache.insert(value, forKey: .nan).map(\.value) }, [0, 1, 2, 3, 4])
        expectNoDifference(cache.count, 0)
    }

    @Test func changesAValueInPlaceAsAUseOfIt() {
        var shared = BoundedCache<String, Shared>()
        shared["a"] = Shared()
        expectNoDifference(shared["a"]?.isUnique(), true)
        var cache = BoundedCache<String, [Int]>(capacity: 2, costLimit: 4) { _, value in (cost: value.count, pinned: false) }
        (cache["a"], cache["b"]) = ([1], [2])
        cache["a"]?.append(3)
        cache["missing"]?.append(4)
        expectNoDifference([cache.count, cache.totalCost], [2, 3])
        expectNoDifference(cache.insert([5], forKey: "c").map(\.key), ["b"])
    }

    @Test func forgetsEveryEntryAndItsCost() {
        var cache = BoundedCache<String, Int>(capacity: 2) { _, cost in (cost: cost, pinned: cost == 7) }
        (cache["a"], cache["b"]) = (7, 1)
        cache.removeAll()
        expectNoDifference([cache.count, cache.totalCost], [0, 0])
        (cache["a"], cache["b"], cache["c"]) = (1, 2, 3)
        expectNoDifference([cache.peek("a"), cache.peek("b"), cache.peek("c")], [nil, 2, 3])
    }

    @Test func aPeekLeavesTheOrderOfUse() {
        var cache = BoundedCache<String, Int>(capacity: 2)
        (cache["a"], cache["b"]) = (1, 2)
        expectNoDifference(cache.peek("a"), 1)
        expectNoDifference(cache.insert(3, forKey: "c").map(\.key), ["a"])
    }
}
