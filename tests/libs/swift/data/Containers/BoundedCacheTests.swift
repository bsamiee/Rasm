internal import Containers
internal import CustomDump
internal import Dispatch
internal import Foundation
internal import PropertyBased
internal import Synchronization
internal import TestSupport
internal import Testing

// --- [FIXTURES] ------------------------------------------------------------------------

private final class Key: Hashable, Sendable {
    let id: Int
    private let onRelease: (@Sendable () -> Void)?

    init(_ id: Int, onRelease: (@Sendable () -> Void)? = nil) { (self.id, self.onRelease) = (id, onRelease) }

    deinit { onRelease?() }

    static func == (lhs: Key, rhs: Key) -> Bool { lhs.id == rhs.id }

    func hash(into hasher: inout Hasher) { hasher.combine(id) }
}

private enum Release: CaseIterable {
    case replacedKey
    case evictedKey
    case evictedValue
    case query
    case competingValue
}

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

    mutating func insert(_ item: Item, forKey key: Int) -> [(key: Int, item: Item)] {
        let replaced = entries.filter { $0.key == key }
        let kept = entries.filter { $0.key != key } + [(key: key, item: item)]
        let unpinned = kept.filter { !$0.item.isPinned }.map(\.key)
        let fitting = (0...unpinned.count).lazy.map { unpinned.prefix($0) }.first { victims in
            let remaining = kept.filter { !victims.contains($0.key) }
            return remaining.count <= (capacity ?? .max) && remaining.lazy.map(\.item.cost).reduce(0, +) <= (costLimit ?? .max)
        }
        let victims = fitting ?? unpinned[...]
        let evicted = victims.last == key ? [key] : Array(victims)
        entries = kept.filter { !evicted.contains($0.key) }
        return replaced + kept.filter { evicted.contains($0.key) }
    }

    mutating func read(_ key: Int) -> Item? {
        let found = entries.filter { $0.key == key }
        entries = entries.filter { $0.key != key } + found
        return found.first?.item
    }

    mutating func removeAll(where predicate: (Item) -> Bool) -> [Int] {
        let removed = entries.filter { predicate($0.item) }.map(\.key)
        entries.removeAll { predicate($0.item) }
        return removed
    }
}

private struct Admission: Sendable {
    static let cases = [
        Self(key: "c", cost: 5, pinned: false, displaced: ["c5"], absent: ["c5"], count: 3, total: 10, next: 1, victim: "a"),
        Self(key: "a", cost: 5, pinned: false, displaced: ["a2", "a5"], absent: ["a2", "a5"], count: 2, total: 8, next: 3, victim: "b"),
        Self(key: "a", cost: 4, pinned: false, displaced: ["a2", "b2"], absent: ["b2"], count: 2, total: 10, next: 1, victim: "a"),
        Self(key: "p", cost: 5, pinned: false, displaced: ["p6"], absent: [], count: 3, total: 9, next: 2, victim: "a"),
        Self(key: "p", cost: 9, pinned: true, displaced: ["p6", "a2", "b2"], absent: ["a2", "b2"], count: 1, total: 9, next: nil, victim: nil),
        Self(key: "q", cost: 8, pinned: true, displaced: ["a2", "b2"], absent: ["a2", "b2"], count: 2, total: 14, next: nil, victim: nil)
    ]

    let key: String
    let cost: Int
    let pinned: Bool

    let displaced: [String]
    let absent: [String]
    let count: Int
    let total: Int

    let next: Int?
    let victim: String?
}

private struct Shared {
    final class Storage {}

    private var storage = Storage()

    mutating func isUnique() -> Bool { isKnownUniquelyReferenced(&storage) }
}

private let operations = Gen.oneOf(
    zip(Gen.int(in: 0...6), Gen.int(in: 0...12)).map(Operation.insert), Gen.int(in: 0...6).map(Operation.read), Gen.int(in: 0...6).map(Operation.remove), Gen.int(in: 6...12).map(Operation.removeCosts)
).array(of: 0...40)

// --- [TESTS] ---------------------------------------------------------------------------

struct BoundedCacheTests {

    // --- [CONCURRENCY]

    @Test(arguments: Release.allCases) private func releasesAfterUnlockingWithTheWinnerInPlace(release: Release) throws {
        let policies = Recorded<Int>()
        let cache = Mutex(
            BoundedCache<Key, Key>(capacity: 1) { _, value in
                policies.append(value.id)
                return (1, false)
            })
        let (released, inspected, worker) = (DispatchSemaphore(value: 0), DispatchSemaphore(value: 0), DispatchGroup())
        let observed = Mutex<Bool?>(nil)
        let inspect: @Sendable () -> Void = {
            released.signal()
            #expect(inspected.wait(timeout: .now() + 5) == .success)
        }
        worker.enter()
        Thread.detachNewThread {
            defer { worker.leave() }
            switch released.wait(timeout: .now() + 10) {
            case .success:
                observed.withLock { $0 = cache.withLockIfAvailable { $0.peek(Key(7))?.id == 22 } }
                inspected.signal()
            case .timedOut: ()
            }
        }
        defer {
            released.signal()
            #expect(worker.wait(timeout: .now() + 5) == .success)
        }
        switch release {
        case .replacedKey:
            cache.withLock { held in held[Key(7, onRelease: inspect)] = Key(11) }
            let change = cache.withLock { held in held.insert(Key(22), forKey: Key(7)) }
            #expect(change.displaced.first?.value.id == 11 && change.absent.isEmpty)
        case .evictedKey, .evictedValue:
            cache.withLock { held in held[Key(3, onRelease: release == .evictedKey ? inspect : nil)] = Key(11, onRelease: release == .evictedValue ? inspect : nil) }
            _ = cache.value(forKey: Key(7)) { Key(22) }
        case .query:
            cache.withLock { held in held[Key(7)] = Key(22) }
            _ = cache.value(forKey: Key(7, onRelease: inspect)) { Key(33) }
        case .competingValue:
            let (started, resume, group) = (DispatchSemaphore(value: 0), DispatchSemaphore(value: 0), DispatchGroup())
            let built = Mutex<[Int]>([])
            [(22, nil as (@Sendable () -> Void)?), (33, inspect)].forEach { id, hook in
                group.enter()
                Thread.detachNewThread {
                    defer { group.leave() }
                    let winner = cache.value(forKey: Key(7)) {
                        started.signal()
                        #expect(resume.wait(timeout: .now() + 5) == .success)
                        return Key(id, onRelease: hook)
                    }
                    built.withLock { $0.append(winner.id) }
                }
            }
            try #require(started.wait(timeout: .now() + 5) == .success && started.wait(timeout: .now() + 5) == .success)
            resume.signal()
            resume.signal()
            #expect(group.wait(timeout: .now() + 5) == .success)
            expectNoDifference(built.withLock(\.self), [22, 22])
            expectNoDifference(policies.elements, [22])
        }
        #expect(observed.withLock(\.self) == true)
    }

    // --- [MODEL]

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
                    case .insert(let key, let cost):
                        let change = cache.insert(Item(cost: cost), forKey: key)
                        let displaced = model.insert(Item(cost: cost), forKey: key)
                        let absent = displaced.filter { pair in !model.entries.contains { $0.key == pair.key } }
                        #expect(change.displaced.elementsEqual(displaced) { actual, expected in actual.key == expected.key && actual.value == expected.item })
                        #expect(change.absent.elementsEqual(absent) { actual, expected in actual.key == expected.key && actual.value == expected.item })
                    case .read(let key): expectNoDifference(cache[key], model.read(key))
                    case .remove(let key):
                        let expected = model.entries.first { $0.key == key }?.item
                        model.entries.removeAll { $0.key == key }
                        expectNoDifference(cache.removeValue(forKey: key), expected)
                    case .removeCosts(let limit): expectNoDifference(cache.removeAll { _, item in item.cost > limit }.map(\.key).sorted(), model.removeAll { $0.cost > limit }.sorted())
                    }
                    expectNoDifference([cache.count, cache.totalCost], [model.entries.count, model.cost])
                }
            }, sourceLocation: #Testing::sourceLocation)
    }

    // --- [ADMISSION]

    @Test(arguments: Admission.cases) private func replacingAPinPaysForItsNewCostOnlyOnce(row: Admission) {
        let charges = Recorded<String>()
        var cache = BoundedCache<String, (cost: Int, pinned: Bool)>(costLimit: 10) { key, value in
            charges.append(key)
            return value
        }
        (cache["p"], cache["a"], cache["b"]) = ((6, true), (2, false), (2, false))
        let change = cache.insert((row.cost, row.pinned), forKey: row.key)
        expectNoDifference(charges.elements, ["p", "a", "b", row.key])
        expectNoDifference(change.displaced.map { "\($0.key)\($0.value.cost)" }, row.displaced)
        expectNoDifference(change.absent.map { "\($0.key)\($0.value.cost)" }, row.absent)
        expectNoDifference([cache.count, cache.totalCost], [row.count, row.total])
        expectNoDifference(row.next.map { cache.insert(($0, false), forKey: "d").absent.map(\.key) }, row.victim.map { [$0] })
    }

    @Test func aReplacementLeavesWithTheKeyItWasStoredUnder() {
        let (first, next) = (Key(7), Key(7))
        var cache = BoundedCache<Key, Int>(capacity: 1)
        cache.insert(11, forKey: first)
        let change = cache.insert(22, forKey: next)
        #expect(change.displaced.map(\.value) == [11] && change.displaced.first?.key === first && change.absent.isEmpty)
        #expect(cache.keys.first === next && cache.peek(first) == 22)
        cache.insert(11, forKey: first)
        cache[next]? += 1
        #expect(cache.keys.first === next && cache.peek(first) == 12)
    }

    @Test(arguments: [false, true]) func aKeyUnequalToItselfIsNeverHeld(isPinned: Bool) {
        var cache = BoundedCache<Double, Int>(capacity: 2) { _, _ in (1, isPinned) }
        expectNoDifference((0..<3).flatMap { cache.insert($0, forKey: .nan).absent.map(\.value) }, [0, 1, 2])
        #expect(cache.isEmpty && cache.totalCost == 0)
    }

    // --- [ORDER]

    @Test func removingSomeVisitsEachEntryOnceAndMovesTheLastIntoTheirPlaces() {
        var cache = BoundedCache<String, Int>()
        ["A", "B", "C", "D", "E"].forEach { cache[$0] = 0 }
        var visited: [String] = []
        let removed = cache.removeAll { key, _ in
            visited.append(key)
            return ["B", "C"].contains(key)
        }
        expectNoDifference([visited, removed.map(\.key), cache.keys], [["A", "B", "C", "D", "E"], ["B", "C"], ["A", "E", "D"]])
    }

    @Test func aCopyKeepsItsOwnOrderOfUse() {
        var used = BoundedCache<String, Int>(capacity: 3)
        ["A", "B", "C"].forEach { used[$0] = 0 }
        var untouched = used
        _ = used["A"]
        used["B"] = nil
        let evicted = ["D", "E"].flatMap { used.insert(0, forKey: $0).absent.map(\.key) }
        expectNoDifference([evicted, untouched.insert(0, forKey: "D").absent.map(\.key)], [["C"], ["A"]])
    }

    // --- [COSTS]

    @Test func aTotalPastTheLargestIntegerComesBackAsItsEntriesLeave() {
        var cache = BoundedCache<String, Int> { _, cost in (cost, false) }
        (cache["a"], cache["b"], cache["c"]) = (.max, .max, 3)
        let totals = ["", "a", "b"].map { key in
            cache.removeValue(forKey: key)
            return cache.totalCost
        }
        expectNoDifference(totals, [.max, .max, 3])
    }

    @Test func pinsPastTheLimitRefuseEvenAFreeEntryUntilTheyLeave() {
        var cache = BoundedCache<String, Int>(costLimit: .max) { _, cost in (cost, cost == .max) }
        (cache["a"], cache["b"]) = (.max, .max)
        let refused = [("", 0), ("a", 0), ("", 1), ("b", 1)].map { removed, cost in
            cache.removeValue(forKey: removed)
            return cache.insert(cost, forKey: "free").absent.map(\.value)
        }
        expectNoDifference(refused, [[0], [], [0, 1], []])
        expectNoDifference(cache.totalCost, 1)
    }

    // --- [FACTORIES]

    @Test(arguments: [(1, [3, 3], [3]), (0, [3, 4], [3, 4])]) func eachValueBuiltIsChargedOnceAndAFailureNever(capacity: Int, values: [Int], charges: [Int]) {
        let charged = Recorded<Int>()
        var cache = BoundedCache<String, Int>(capacity: capacity) { _, value in
            charged.append(value)
            return (1, false)
        }
        #expect(throws: Refusal()) { try cache.value(forKey: "a") { () throws(Refusal) -> Int in throw Refusal() } }
        expectNoDifference(charged.elements, [])
        let read = [3, 4].map { made in cache.value(forKey: "a") { made } }
        expectNoDifference([read, charged.elements], [values, charges])
    }

    @Test func anAbsentValueIsBuiltOnce() {
        var builds = 0
        let cache = Mutex(BoundedCache<String, Int?>(capacity: 2))
        let read = ([nil, 9] as [Int?]).map { made in
            cache.value(forKey: "a") {
                builds += 1
                return made
            }
        }
        expectNoDifference(read, [nil, nil])
        expectNoDifference(cache.withLock { $0.peek("a") }, .some(nil))
        expectNoDifference(builds, 1)
    }

    @Test func aFactoryThatThrowsKeepsWhatItInsertedOnItsWay() {
        let cache = Mutex(BoundedCache<String, Int>(capacity: 2))
        #expect(throws: Refusal()) {
            try cache.value(forKey: "a") { () throws(Refusal) -> Int in
                _ = cache.value(forKey: "a") { 3 }
                throw Refusal()
            }
        }
        expectNoDifference(cache.withLock { $0.peek("a") }, 3)
    }

    // --- [EDITS]

    @Test func anEditHoldsItsValueAlone() {
        var cache = BoundedCache<String, Shared>()
        cache["a"] = Shared()
        expectNoDifference([cache["a"]?.isUnique(), cache["b"]?.isUnique()], [true, nil])
    }

    @Test func anEditThatThrowsIsStillChargedAndPinned() {
        func edit(_ entry: inout Int?, to value: Int) throws(Refusal) {
            entry = value
            throw Refusal()
        }
        var cache = BoundedCache<Int, Int>(capacity: 1) { _, value in (value, value == 7) }
        cache[1] = 0
        #expect(throws: Refusal()) { try edit(&cache[1], to: 7) }
        expectNoDifference(cache.totalCost, 7)
        expectNoDifference(cache.insert(1, forKey: 2).absent.map(\.key), [2])
        #expect(throws: Refusal()) { try edit(&cache[1], to: 0) }
        expectNoDifference(cache.insert(1, forKey: 2).absent.map(\.key), [1])
    }
}
