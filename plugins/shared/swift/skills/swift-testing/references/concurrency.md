# [CONCURRENCY]

Control the order of work through an executor or a dependency. The examples test a delayed `retry`, a `Cache` actor that joins fetches for one key and a search field that waits for typing to pause.

## [01]-[TIME]

Drain a manual executor until the retry registers its sleep on `TestClock`. After each advance, run the jobs the clock woke.

```swift
final class ManualExecutor: TaskExecutor {
    private let held = Mutex<ArraySlice<UnownedJob>?>([])

    func enqueue(_ job: consuming ExecutorJob) {
        let job = UnownedJob(job)
        held.withLock { $0?.append(job) } ?? globalConcurrentExecutor.enqueue(job)
    }

    func runUntilIdle() {
        AnyIterator { self.held.withLock { $0?.popFirst() } }
            .forEach { unsafe $0.runSynchronously(on: self.asUnownedTaskExecutor()) }
    }

    func release() { held.withLock { $0.take() }?.forEach { globalConcurrentExecutor.enqueue($0) } }
}

@Test func retriesOnceTheDelayPasses() async throws {
    enum Refusal: Error { case offline }
    let executor = ManualExecutor(), clock = TestClock(), attempts = Atomic(0)
    let work = Task(executorPreference: executor) {
        try await retry(after: .seconds(5), clock: clock) {
            switch attempts.wrappingAdd(1, ordering: .relaxed).newValue {
            case 1: throw Refusal.offline
            case let attempt: attempt
            }
        }
    }
    defer {
        work.cancel()
        executor.release()
        _ = await work.result
    }
    executor.runUntilIdle()
    await clock.advance(by: .seconds(4))
    executor.runUntilIdle()
    #expect(attempts.load(ordering: .relaxed) == 1)
    await clock.advance(by: .seconds(1))
    executor.runUntilIdle()
    try #require(attempts.load(ordering: .relaxed) == 2)
    executor.release()
    let result = try await work.value
    #expect(result == 2)
}
```

- Executor preferences reach nonisolated async functions, default actors, `async let` and task group children
- Observe independent tasks, main actor work, custom executors and external callbacks separately
- Require the second attempt before awaiting the result. A retry still waiting on a later deadline can hang there
- `release()` sends pending and future jobs to the pool. Release before joining the task on both success and early exit

## [02]-[INTERLEAVINGS]

Hold the reply until both callers have entered the cache. Finish the stream so a duplicate fetch returns and the count exposes it.

```swift
@Test func secondReadJoinsTheFirst() async {
    let executor = ManualExecutor(), fetches = Mutex(0), (replies, reply) = AsyncStream<String>.makeStream()
    let cache = Cache { _ in
        fetches.withLock { $0 += 1 }
        return await replies.first { _ in true } ?? "ended"
    }
    let first = Task(executorPreference: executor) { await cache.value(7) }
    let second = Task(executorPreference: executor) { await cache.value(7) }
    executor.runUntilIdle()
    reply.yield("value")
    reply.finish()
    executor.release()
    let values = [await first.value, await second.value]
    #expect(values == ["value", "value"])
    #expect(fetches.withLock(\.self) == 1)
}
```

## [03]-[HELD_CALLS]

For work outside the test executor, have the dependency report each call and wait for a reply. Give each call its own stream so cancelling one reader leaves later calls intact.

```swift
final class StepClock: Clock {
    let pauses = AsyncStream<(delay: Duration, reply: AsyncStream<Void>.Continuation)>.makeStream()
    let minimumResolution = Duration.zero
    private let instant = Mutex(ContinuousClock().systemEpoch)
    var now: ContinuousClock.Instant { instant.withLock(\.self) }

    func sleep(until deadline: ContinuousClock.Instant, tolerance _: Duration?) async throws {
        try Task.checkCancellation()
        switch now.duration(to: deadline) {
        case ...Duration.zero: return
        case let delay:
            let (replies, reply) = AsyncStream<Void>.makeStream()
            pauses.continuation.yield((delay, reply))
            _ = await replies.first { _ in true }
            try instant.withLock { now in
                try Task.checkCancellation()
                now = max(now, deadline)
            }
        }
    }
}
```

The observable `SearchModel` cancels its previous search in `type(_:)` and returns the task that publishes the new result. Its `stop()` cancels and joins outstanding work. Receive each pause before the next edit so the test observes cancellation during the delay.

```swift
@MainActor @Test(.timeLimit(.minutes(1))) func searchesOnceTypingPauses() async throws {
    try await confirmation { searched in
        let clock = StepClock()
        let model = SearchModel(clock: clock) { text in
            searched()
            return [text]
        }
        defer { await model.stop() }
        @MainActor func edit(_ text: String) async throws -> (task: Task<Void, Never>, reply: AsyncStream<Void>.Continuation) {
            let task = model.type(text)
            var pending = clock.pauses.stream.makeAsyncIterator()
            let pause = try #require(await pending.next(isolation: #isolation))
            #expect(pause.delay == .milliseconds(300))
            return (task, pause.reply)
        }
        let first = try await edit("t")
        let second = try await edit("te")
        let last = try await edit("tea")
        #expect(first.task.isCancelled)
        #expect(second.task.isCancelled)
        await first.task.value
        await second.task.value
        last.reply.yield()
        await last.task.value
        #expect(model.results == ["tea"])
    }
}
```

- A cancelled reader can still receive a buffered reply. Check cancellation under the lock before advancing `now`
- Join cancelled searches and the final publishing task inside `confirmation` to count every search
- For fallible requests, pair each input with a reply stream of `Result<Output, Failure>` and have the dependency call `get()` on the reply
- To test a late reply, answer the newer request first and verify that the older response cannot replace its result
