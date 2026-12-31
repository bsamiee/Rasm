internal import AsyncAlgorithms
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
        let rest = await (1...3).async.reduce(into: [Int?]()) { received, index in
            gates[index].resolve()
            received.append(await started.next())
        }
        [4, 0].forEach { index in gates[index].resolve() }
        #expect(Set(first) == [0, 1])
        expectNoDifference(rest, [2, 3, 4])
        let received = await mapped
        expectNoDifference(received, values)
        expectNoDifference(active.withLock(\.peak), 2)
    }

    @Test func theFirstFailureEndsTheRest() async {
        await refusesFurtherWork { operation async throws(Refusal) in
            _ = try await (0..<5).concurrentMap(maxConcurrent: 2, operation)
        }
    }

    @Test func theFirstFailedEffectJoinsItsPeersBeforeThrowing() async {
        await refusesFurtherWork { operation async throws(Refusal) in
            try await (0..<5).concurrentForEach(maxConcurrent: 2, operation)
        }
    }

    @Test func aReturnedFailureKeepsItsPositionOnASlice() async {
        let answers = await [7, 8, 9, 10][1...].concurrentMap(maxConcurrent: 2) { value -> Result<Int, Refusal> in
            value == 9 ? .failure(Refusal("9")) : .success(value)
        }
        expectNoDifference(answers, [.success(8), .failure(Refusal("9")), .success(10)])
    }

    @Test(arguments: [[], [8, 9, 10]]) func visitsEachElementOnce(values: [Int]) async {
        let seen = Recorded<Int>()
        await values.concurrentForEach(maxConcurrent: 2) { value in seen.append(value) }
        expectNoDifference(seen.elements.sorted(), values)
    }

    private func refusesFurtherWork(
        _ run: @escaping @Sendable (@escaping @Sendable (Int) async throws(Refusal) -> Void) async throws(Refusal) -> Void,
        sourceLocation: SourceLocation = #Testing::sourceLocation
    ) async {
        let starts = Mutex<Set<Int>>([])
        let waiting = Deferred<Void, Never>()
        let cancelled = Deferred<Bool, Never>()
        let release = Deferred<Void, Never>()
        let returned = Deferred<Void, Never>()
        async let outcome = Result { () async throws(Refusal) in
            defer { returned.resolve() }
            try await run { index async throws(Refusal) in
                starts.withLock { started in _ = started.insert(index) }
                switch index {
                case 1:
                    _ = await waiting.outcome()
                    throw Refusal("1")
                default:
                    waiting.resolve()
                    _ = await Result(catching: Task.waitForCancellation)
                    cancelled.resolve(Task.isCancelled)
                    _ = await release.wait()
                }
            }
        }
        #expect(await cancelled.outcome() == .success(true), sourceLocation: sourceLocation)
        #expect(!returned.isResolved, sourceLocation: sourceLocation)
        release.resolve()
        let finished = await outcome
        #expect(throws: Refusal("1"), sourceLocation: sourceLocation) { try finished.get() }
        #expect(starts.withLock(\.self) == [0, 1], sourceLocation: sourceLocation)
    }
}
