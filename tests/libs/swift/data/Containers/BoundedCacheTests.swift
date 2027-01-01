internal import Containers
internal import CustomDump
internal import Dispatch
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

private enum Release: CaseIterable, Codable {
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
        let replaced = remove(key).map { [$0] } ?? []
        let kept = entries + [(key: key, item: item)]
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
        remove(key).map { entry in
            entries.append(entry)
            return entry.item
        }
    }

    mutating func remove(_ key: Int) -> (key: Int, item: Item)? { entries.firstIndex { $0.key == key }.map { entries.remove(at: $0) } }

    mutating func removeAll(where predicate: (Item) -> Bool) -> [Int] {
        let removed = entries.filter { predicate($0.item) }.map(\.key)
        entries.removeAll { predicate($0.item) }
        return removed
    }
}

private struct Charge: Equatable, Encodable, Sendable {
    let key: String
    let cost: Int
    let pinned: Bool

    init(_ key: String, _ cost: Int, pinned: Bool = false) { (self.key, self.cost, self.pinned) = (key, cost, pinned) }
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
        let worker = DispatchGroup()
        let observed = Recorded<Bool?>()
        let returned = Recorded<Bool>()
        let inspect: @Sendable () -> Void = {
            DispatchQueue.global().async(group: worker) { observed.append(cache.withLockIfAvailable { $0.peek(Key(7))?.id == 22 }) }
            returned.append(worker.wait(timeout: .now() + 5) == .success)
        }
        defer { #expect(worker.wait(timeout: .now() + 5) == .success) }
        switch release {
        case .replacedKey:
            cache.withLock { held in held[Key(7, onRelease: inspect)] = Key(11) }
            let change = cache.withLock { held in held.insert(Key(22), forKey: Key(7)) }
            #expect(change.displaced.first?.value.id == 11)
            #expect(change.absent.isEmpty)
        case .evictedKey, .evictedValue:
            cache.withLock { held in held[Key(3, onRelease: release == .evictedKey ? inspect : nil)] = Key(11, onRelease: release == .evictedValue ? inspect : nil) }
            _ = cache.value(forKey: Key(7)) { Key(22) }
        case .query:
            cache.withLock { held in held[Key(7)] = Key(22) }
            _ = cache.value(forKey: Key(7, onRelease: inspect)) { Key(33) }
        case .competingValue:
            let (started, resume, competing) = (DispatchSemaphore(value: 0), DispatchSemaphore(value: 0), DispatchGroup())
            let built = Recorded<Int>()
            let resumed = Recorded<Bool>()
            DispatchQueue.global().async(group: competing) {
                let value = cache.value(forKey: Key(7)) {
                    started.signal()
                    resumed.append(resume.wait(timeout: .now() + 5) == .success)
                    return Key(33, onRelease: inspect)
                }
                built.append(value.id)
            }
            defer {
                resume.signal()
                #expect(competing.wait(timeout: .now() + 5) == .success)
                expectNoDifference(resumed.elements, [true])
                expectNoDifference(built.elements, [22, 22])
                expectNoDifference(policies.elements, [22])
            }
            try #require(started.wait(timeout: .now() + 5) == .success)
            built.append(cache.value(forKey: Key(7)) { Key(22) }.id)
        }
        expectNoDifference(returned.elements, [true])
        expectNoDifference(observed.elements, [true])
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
                        let item = Item(cost: cost)
                        let change = cache.insert(item, forKey: key)
                        let displaced = model.insert(item, forKey: key)
                        let absent = displaced.filter { pair in !model.entries.contains { $0.key == pair.key } }
                        #expect(change.displaced.elementsEqual(displaced) { actual, expected in actual.key == expected.key && actual.value == expected.item })
                        #expect(change.absent.elementsEqual(absent) { actual, expected in actual.key == expected.key && actual.value == expected.item })
                    case .read(let key): expectNoDifference(cache[key], model.read(key))
                    case .remove(let key): expectNoDifference(cache.removeValue(forKey: key), model.remove(key)?.item)
                    case .removeCosts(let limit): expectNoDifference(cache.removeAll { _, item in item.cost > limit }.map(\.key).sorted(), model.removeAll { $0.cost > limit }.sorted())
                    }
                    expectNoDifference([cache.count, cache.totalCost], [model.entries.count, model.cost])
                }
            }, sourceLocation: #Testing::sourceLocation)
    }

    // --- [ADMISSION]

    @Test(
        arguments: [
            (.init("c", 5), [.init("c", 5)], ["p": 6, "a": 2, "b": 2], 1, "a"), (.init("a", 5), [.init("a", 2), .init("a", 5)], ["p": 6, "b": 2], 3, "b"),
            (.init("a", 4), [.init("a", 2), .init("b", 2)], ["p": 6, "a": 4], 1, "a"), (.init("p", 5), [.init("p", 6, pinned: true)], ["p": 5, "a": 2, "b": 2], 2, "a"),
            (.init("p", 9, pinned: true), [.init("p", 6, pinned: true), .init("a", 2), .init("b", 2)], ["p": 9], nil, nil),
            (.init("q", 8, pinned: true), [.init("a", 2), .init("b", 2)], ["p": 6, "q": 8], nil, nil)
        ] as [(Charge, [Charge], [String: Int], Int?, String?)]) private func replacingAPinPaysForItsNewCostOnlyOnce(
            candidate: Charge, displaced: [Charge], kept: [String: Int], next: Int?, victim: String?
        )
    {
        let charges = Recorded<String>()
        var cache = BoundedCache<String, (cost: Int, pinned: Bool)>(costLimit: 10) { key, value in
            charges.append(key)
            return value
        }
        (cache["p"], cache["a"], cache["b"]) = ((6, true), (2, false), (2, false))
        let change = cache.insert((candidate.cost, candidate.pinned), forKey: candidate.key)
        func charge(_ entry: (key: String, value: (cost: Int, pinned: Bool))) -> Charge { Charge(entry.key, entry.value.cost, pinned: entry.value.pinned) }
        let absent = displaced.filter { kept[$0.key] == nil }
        expectNoDifference(charges.elements, ["p", "a", "b", candidate.key])
        expectNoDifference(change.displaced.map(charge), displaced)
        expectNoDifference(change.absent.map(charge), absent)
        #expect(change.absent.startIndex == displaced.count - absent.count)
        expectNoDifference([cache.count, cache.totalCost], [kept.count, kept.values.reduce(0, +)])
        let retained = cache.keys.compactMap { key in cache.peek(key).map { (key, $0.cost) } }
        expectNoDifference(Dictionary(uniqueKeysWithValues: retained), kept)
        expectNoDifference(next.map { cache.insert(($0, false), forKey: "d").absent.map(\.key) }, victim.map { [$0] })
    }

    @Test(arguments: [(3, [2], [], 10), (4, [2, 4], [2, 4], 7)] as [(Int, [Int], [Int], Int)]) func admitsExactlyWhatFitsBesideAPin(cost: Int, displaced: [Int], absent: [Int], total: Int) {
        var cache = BoundedCache<String, Int>(costLimit: 10) { key, value in (value, key == "pin") }
        (cache["pin"], cache["item"]) = (7, 2)
        let change = cache.insert(cost, forKey: "item")
        expectNoDifference(change.displaced.map(\.value), displaced)
        expectNoDifference(change.absent.map(\.value), absent)
        #expect(cache.totalCost == total)
    }

    @Test func aReplacementLeavesWithTheKeyItWasStoredUnder() {
        let (first, next) = (Key(7), Key(7))
        var cache = BoundedCache<Key, Int>(capacity: 1)
        cache.insert(11, forKey: first)
        let change = cache.insert(22, forKey: next)
        #expect(change.displaced.map(\.value) == [11])
        #expect(change.displaced.first?.key === first)
        #expect(change.absent.isEmpty)
        #expect(cache.keys.first === next)
        #expect(cache.peek(first) == 22)
        cache.insert(11, forKey: first)
        cache[next]? += 1
        #expect(cache.keys.first === next)
        #expect(cache.peek(first) == 12)
    }

    @Test(arguments: [false, true]) func aKeyUnequalToItselfIsNeverHeld(isPinned: Bool) {
        var cache = BoundedCache<Double, Int>(capacity: 2) { _, _ in (1, isPinned) }
        expectNoDifference((0..<3).flatMap { cache.insert($0, forKey: .nan).absent.map(\.value) }, [0, 1, 2])
        #expect(cache.isEmpty)
        #expect(cache.totalCost == 0)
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

    @Test func aPinMovedIntoAHoleSurvivesFurtherEvictions() {
        var cache = BoundedCache<String, Int>(capacity: 3) { key, _ in (0, key == "pin") }
        ["A", "B", "pin"].forEach { cache[$0] = 1 }
        cache["A"] = nil
        let evicted = ["C", "D", "E"].flatMap { cache.insert(1, forKey: $0).absent.map(\.key) }
        expectNoDifference(evicted, ["B", "C"])
        #expect(cache.peek("pin") == 1)
    }

    @Test func aCopyKeepsItsOwnOrderOfUse() {
        var used = BoundedCache<String, Int>(capacity: 3)
        ["A", "B", "C"].forEach { used[$0] = 0 }
        var untouched = used
        expectNoDifference(untouched.peek("A"), 0)
        _ = used["A"]
        used["B"] = nil
        let evicted = ["D", "E"].flatMap { used.insert(0, forKey: $0).absent.map(\.key) }
        expectNoDifference([evicted, untouched.insert(0, forKey: "D").absent.map(\.key)], [["C"], ["A"]])
    }

    // --- [COSTS]

    @Test(arguments: [0, -1]) func onlyAPinCanStayAtZeroCapacity(limit: Int) {
        var cache = BoundedCache<String, Int>(capacity: limit, costLimit: limit) { key, value in (value, key == "pin") }
        cache["pin"] = -1
        expectNoDifference(cache.insert(0, forKey: "free").absent.map(\.key), ["free"])
        expectNoDifference(cache.keys, ["pin"])
        #expect(cache.totalCost == 0)
    }

    @Test func clearingDropsPinsAndChargesButKeepsTheAdmissionPolicy() {
        var cache = BoundedCache<String, Int>(capacity: 2, costLimit: 5) { key, cost in (cost, key == "pin") }
        cache["pin"] = .max
        cache.removeAll()
        expectNoDifference(cache.keys, [])
        expectNoDifference(cache.totalCost, 0)
        cache["pin"] = 3
        cache["A"] = 1
        expectNoDifference(cache.insert(1, forKey: "B").absent.map(\.key), ["A"])
        expectNoDifference(cache.insert(3, forKey: "C").absent.map(\.key), ["C"])
        expectNoDifference(cache.keys, ["pin", "B"])
        expectNoDifference(cache.totalCost, 4)
    }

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
        let change = cache.withLock { $0.insert(9, forKey: "a") }
        expectNoDifference(change.displaced.map(\.value), [nil])
        #expect(change.absent.isEmpty)
    }

    @Test(arguments: [(.success(4), .success(3)), (.failure(Refusal()), .failure(Refusal()))] as [(Result<Int, Refusal>, Result<Int, Refusal>)]) func aNestedInsertionWinsEvenWhenItsFactoryThrows(
        factory: Result<Int, Refusal>, expected: Result<Int, Refusal>
    ) {
        let cache = Mutex(BoundedCache<String, Int>(capacity: 2))
        let outcome = Result { () throws(Refusal) in
            try cache.value(forKey: "a") { () throws(Refusal) -> Int in
                _ = cache.value(forKey: "a") { 3 }
                return try factory.get()
            }
        }
        expectNoDifference(outcome, expected)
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
