internal import Concurrency
internal import CustomDump
internal import Synchronization
internal import Testing

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.timeLimit(.minutes(1))) struct CollectionTests {
    @Test func mapsInInputOrderWithinItsLimit() async {
        let gates = (0..<5).map { _ in Deferred<Void, Never>() }
        let (starts, start) = AsyncStream<Int>.makeStream()
        let active = Mutex((now: 0, peak: 0))
        async let mapped = gates.indices.concurrentMap(maxConcurrent: 2) { index in
            active.withLock { count in count = (count.now + 1, max(count.peak, count.now + 1)) }
            start.yield(index)
            _ = await gates[index].outcome()
            active.withLock { count in count.now -= 1 }
            return index * 10
        }
        var started = starts.makeAsyncIterator()
        let first = [await started.next(), await started.next()].compactMap(\.self)
        gates[1].resolve()
        let third = await started.next()
        [4, 3, 2, 0].forEach { index in gates[index].resolve() }
        #expect(Set(first) == [0, 1])
        #expect(third == 2)
        #expect(await mapped == [0, 10, 20, 30, 40])
        expectNoDifference(active.withLock(\.peak), 2)
    }

    @Test func theFirstFailureEndsTheRest() async {
        let starts = Mutex<Set<Int>>([])
        let outcome = await Result { () async throws(Refusal) in
            try await (0..<5).concurrentMap(maxConcurrent: 2) { index async throws(Refusal) in
                starts.withLock { started in _ = started.insert(index) }
                switch index {
                case 1: throw Refusal(field: "1")
                default: _ = await Deferred<Void, Never>().outcome()
                }
            }
        }
        #expect(throws: Refusal(field: "1")) { try outcome.get() }
        expectNoDifference(starts.withLock(\.self), [0, 1])
    }
}
