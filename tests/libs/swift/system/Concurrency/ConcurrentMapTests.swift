internal import Concurrency
internal import CustomDump
internal import Synchronization
internal import TestSupport
internal import Testing

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.timeLimit(.minutes(1))) struct ConcurrentMapTests {
    @Test func mapsInInputOrderWithinItsLimit() async {
        let values: [Int?] = [0, 10, nil, 30, 40]
        let gates = values.map { _ in Deferred<Void, Never>() }
        let (starts, start) = AsyncStream<Int>.makeStream()
        let active = Mutex((now: 0, peak: 0))
        async let mapped = gates.indices.concurrentMap(maxConcurrent: 2) { index in
            active.withLock { count in count = (count.now + 1, max(count.peak, count.now + 1)) }
            start.yield(index)
            _ = await gates[index].outcome()
            active.withLock { count in count.now -= 1 }
            return values[index]
        }
        var started = starts.makeAsyncIterator()
        let first = [await started.next(), await started.next()].compactMap(\.self)
        gates[1].resolve()
        let third = await started.next()
        [4, 3, 2, 0].forEach { index in gates[index].resolve() }
        #expect(Set(first) == [0, 1])
        #expect(third == 2)
        let received = await mapped
        expectNoDifference(received, values)
        expectNoDifference(active.withLock(\.peak), 2)
    }

    @Test func theFirstFailureEndsTheRest() async {
        let starts = Mutex<Set<Int>>([])
        let waiting = Deferred<Void, Never>()
        let cancelled = Deferred<Bool, Never>()
        await #expect(throws: Refusal(field: "1")) {
            try await (0..<5).concurrentMap(maxConcurrent: 2) { index async throws(Refusal) in
                starts.withLock { started in _ = started.insert(index) }
                switch index {
                case 1:
                    _ = await waiting.outcome()
                    throw Refusal(field: "1")
                default:
                    waiting.resolve()
                    _ = await Result(catching: Task.waitForCancellation)
                    cancelled.resolve(Task.isCancelled)
                }
            }
        }
        expectNoDifference(starts.withLock(\.self), [0, 1])
        #expect(await cancelled.outcome() == .success(true))
    }
}
