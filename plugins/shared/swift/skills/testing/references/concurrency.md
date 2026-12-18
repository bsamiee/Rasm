# [CONCURRENCY]

Absence and order are exact once a test runs or releases each piece of concurrent work itself. Snippets test example code: `retry` repeats a throwing call after a delay on its clock, `Cache` is an actor joining fetches of one key, and `SearchModel` is a `@MainActor` observable class with a `type(_:)` that cancels its last search, sleeps on its clock, then shows what its closure finds.

## [01]-[TIME]

Sleeps and `Task.yield()` guess at when other work has run. Task executors driven by a test run every job to its next suspension and return, so each line of a test knows what has happened:

```swift
final class ManualExecutor: TaskExecutor {
    private let held = Mutex<ArraySlice<UnownedJob>?>([])

    func enqueue(_ job: consuming ExecutorJob) {
        let job = UnownedJob(job)
        held.withLock { $0?.append(job) } ?? globalConcurrentExecutor.enqueue(job)
    }

    func runUntilIdle() { AnyIterator { self.held.withLock { $0?.popFirst() } }.forEach { unsafe $0.runSynchronously(on: self.asUnownedTaskExecutor()) } }

    func release() { (held.withLock { $0.take() } ?? []).forEach { globalConcurrentExecutor.enqueue($0) } }
}

@Test func retriesOnceTheDelayPasses() async throws {
    let executor = ManualExecutor(), clock = TestClock(), attempts = Atomic(0)
    let work = Task(executorPreference: executor) {
        try await retry(after: .seconds(5), clock: clock) {
            switch attempts.wrappingAdd(1, ordering: .relaxed).newValue {
            case 1: throw Refusal.offline
            case let attempt: attempt
            }
        }
    }
    executor.runUntilIdle()
    await clock.advance(by: .seconds(4))
    executor.runUntilIdle()
    #expect(attempts.load(ordering: .relaxed) == 1)
    await clock.advance(by: .seconds(1))
    executor.runUntilIdle()
    try #require(attempts.load(ordering: .relaxed) == 2)
    #expect(try await work.value == 2)
}
```

- `TestClock.advance` wakes only sleeps already registered, so `runUntilIdle()` stands before it, and after it to run what woke
- Executor preference covers nonisolated async functions, default actors, `async let`, and group children, so absence is exact once it is idle
- `Task { }` inside tested code, `@MainActor` work, actors with their own executor, and callbacks run elsewhere and resume their caller later
- Callers they resume enter a queue nobody runs, which hangs a test past `.timeLimit`, so `release()` hands that queue to the pool before an `await`
- `#require` on a recorded effect stands before `await work.value`, as code waiting on a later deadline hangs its test there
- `@MainActor` tests register a sleep through an executor, as one called from `Task.immediate` there leaves the main actor before it registers
- Under `TASK_MEGA_YIELD_COUNT=0` a sleep not yet registered misses every `advance`, so a model starting its own `Task` takes a held clock

## [02]-[INTERLEAVINGS]

Interleavings become cases once a test holds a dependency's reply and drives each caller to a known point:

```swift
@Test func secondReadJoinsTheFirst() async {
    let executor = ManualExecutor(), fetches = Mutex(0), (replies, reply) = AsyncStream<String>.makeStream()
    let cache = Cache { _ in
        fetches.withLock { $0 += 1 }
        return await replies.first { _ in true } ?? "ended"
    }
    let first = Task(executorPreference: executor) { await cache.value(7) }, second = Task(executorPreference: executor) { await cache.value(7) }
    executor.runUntilIdle()
    reply.yield("value")
    reply.finish()
    executor.release()
    let values = [await first.value, await second.value]
    #expect(values == ["value", "value"])
    #expect(fetches.withLock(\.self) == 1)
}
```

- Actors admit a second caller at each `await`, so a test of an actor suspends its dependency and sends that caller in
- Finished replies answer a second fetch as well, so an actor missing its join fails on `fetches` in place of hanging

## [03]-[HELD_CALLS]

Code starting its own tasks (a `@MainActor` model, `Task { }` in an actor) runs where no test executor reaches, so its dependencies report how far it came. Each call arrives in a stream and stays suspended until a test answers it:

```swift
struct Call<Input: Sendable, Output: Sendable>: Sendable {
    let input: Input, reply: AsyncStream<Output>.Continuation

    static func held() -> (calls: AsyncStream<Self>, dependency: @Sendable (Input) async throws -> Output) {
        let (calls, call) = AsyncStream<Self>.makeStream()
        let dependency: @Sendable (Input) async throws -> Output = { input in
            let (replies, reply) = AsyncStream<Output>.makeStream()
            call.yield(Self(input: input, reply: reply))
            let output = await replies.first { _ in true }
            try Task.checkCancellation()
            return try #require(output)
        }
        return (calls, dependency)
    }
}

struct HeldClock: Clock {
    let pause: @Sendable (Duration) async throws -> Void, now = ContinuousClock.now, minimumResolution = Duration.zero

    func sleep(until deadline: ContinuousClock.Instant, tolerance: Duration?) async throws { try await pause(now.duration(to: deadline)) }
}

@MainActor @Test(.timeLimit(.minutes(1))) func searchesOnceTypingPauses() async {
    let (pauses, pause) = Call<Duration, Void>.held(), searched = Mutex<[String]>([])
    let model = SearchModel(clock: HeldClock(pause: pause)) { text in
        searched.withLock { $0.append(text) }
        return [text]
    }
    ["t", "te", "tea"].forEach(model.type)
    let calls = await pauses.prefix(3).reduce(into: []) { $0.append($1) }
    #expect(calls.map(\.input) == [.milliseconds(300), .milliseconds(300), .milliseconds(300)])
    calls.forEach { $0.reply.yield() }
    _ = await Observations { model.results }.contains(["tea"])
    #expect(model.results == ["tea"])
    #expect(searched.withLock(\.self) == ["tea"])
}
```

- Calls answered in another order than they came test a late reply, which must not replace a newer result
- Cancelled readers still receive an element their stream buffered, so a held call checks cancellation after its reply, as a real sleep does
- Cancelling one reader ends its stream for every later one, so each call waits on a stream of its own
- `Observations { }.contains(_:)` waits for a state or for cancellation, where `first(where:)` fails to compile on the main actor
- `.timeLimit` ends a wait for a call never made or a state never reached, and the expectation after it prints what stands there instead
- `now` stands still here, so code subtracting instants takes a `final class` clock with `now` in a `Mutex` a test moves before each answer
- Absence is read from the whole log after the last answer took effect, where a check between events passes before wrong work has run
- Methods starting work no dependency reports return its `Task`, and a test awaits `value`
