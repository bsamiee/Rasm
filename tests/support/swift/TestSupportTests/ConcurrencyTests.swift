internal import CustomDump
internal import Synchronization
internal import TestSupport
internal import Testing

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.timeLimit(.minutes(1))) struct ConcurrencyTests {
    private enum Refusal: Error { case bind, body, close, pause, socket }

    // --- [EXECUTOR]

    @Test func jobsRunOnlyWhileTheTestRunsThem() async {
        let executor = ManualExecutor()
        let log = Mutex<[String]>([])
        let (replies, reply) = AsyncStream<String>.makeStream()
        let work = Task(executorPreference: executor) {
            log.withLock { $0.append("started") }
            let answer = await replies.first { _ in true }
            log.withLock { $0.append(answer ?? "ended") }
        }
        #expect(executor.pending == 1)
        let untouched = log.withLock(\.self)
        executor.runUntilIdle()
        let suspended = log.withLock(\.self)
        reply.yield("answered")
        executor.release()
        await work.value
        #expect(executor.pending == nil)
        let finished = log.withLock(\.self)
        expectNoDifference([untouched, suspended, finished], [[], ["started"], ["started", "answered"]])
    }

    // --- [CLOCK]

    @Test func aHeldClockReachesTheDeadlineOnceAnswered() async throws {
        let (pauses, pause) = Call<Duration, Void>.held()
        let clock = HeldClock(pause: pause)
        let start = clock.now
        async let sleep: Void = clock.sleep(for: .seconds(5))
        let call = try #require(await pauses.first { _ in true })
        clock.advance(by: .seconds(2))
        let held = start.duration(to: clock.now)
        call.answer()
        try await sleep
        #expect(call.input == .seconds(5))
        let slept = start.duration(to: clock.now)
        #expect(held == .seconds(2))
        #expect(slept == .seconds(5))
    }

    @Test func aClockCancelledInItsPauseStaysWhereItWas() async throws {
        let (pauses, pause) = Call<Duration, Void>.held()
        var pending = pauses.makeAsyncIterator()
        let clock = HeldClock { duration in do { try await pause(duration) } catch where Task.isCancelled { throw Refusal.pause } }
        let start = clock.now
        try await withThrowingTaskGroup { sleepers in
            sleepers.addTask { try await clock.sleep(for: .seconds(5)) }
            let first = try #require(await pending.next())
            async let survivor: Void = clock.sleep(for: .seconds(2))
            let second = try #require(await pending.next())
            sleepers.cancelAll()
            first.answer()
            let cancelled = await sleepers.nextResult()
            #expect(throws: CancellationError.self) { try cancelled?.get() }
            #expect(start.duration(to: clock.now) == .zero)
            second.answer()
            try await survivor
        }
        #expect(start.duration(to: clock.now) == .seconds(2))
        await #expect(throws: CancellationError.self) {
            async let dropped: Void = clock.sleep(for: .seconds(1))
            _ = try #require(await pending.next())
            try await dropped
        }
        #expect(start.duration(to: clock.now) == .seconds(2))
    }

    // --- [SERVICE]

    @Test(arguments: [true, false]) func aServiceClosesBeforeReturningTheBodyResult(refused: Bool) async throws {
        let stopped = Mutex(false)
        let result = await Result {
            try await withService { ready in
                ready(8_080)
                _ = await Result(catching: Task.waitForCancellation)
                stopped.withLock { $0 = true }
                try Task.checkCancellation()
            } _: { port in
                switch refused {
                case true: throw Refusal.body
                case false: return port
                }
            }
        }
        #expect(stopped.withLock(\.self) == true)
        switch result {
        case .success(let port):
            #expect(!refused)
            #expect(port == 8_080)
        case .failure(let failure):
            #expect(refused)
            #expect(failure as? Refusal == .body)
        }
    }

    @Test func theBodyFailsWithItsOwnErrorWhenTheServiceFailsToo() async {
        await withKnownIssue {
            await #expect(throws: Refusal.body) {
                try await withService { ready in
                    ready(())
                    _ = await Result(catching: Task.waitForCancellation)
                    throw Refusal.close
                } _: { () in
                    throw Refusal.body
                }
            }
        } matching: { issue in
            issue.error as? Refusal == .close
        }
    }

    @Test func aServiceThatDiesEndsTheBodyWaitingForIt() async {
        let (deaths, death) = AsyncStream<Void>.makeStream()
        await #expect(throws: Refusal.socket) {
            try await withService { ready in
                ready(())
                _ = await deaths.first { _ in true }
                throw Refusal.socket
            } _: { () in
                death.yield()
                _ = await Result(catching: Task.waitForCancellation)
                try Task.checkCancellation()
            }
        }
    }

    @Test func aServiceThatNeverGetsReadyThrowsItsOwnError() async {
        await #expect(throws: Refusal.bind) {
            try await withService { (_: @Sendable (Int) -> Void) in
                throw Refusal.bind
            } _: { _ in
                Issue.record("The body ran without a bound socket")
            }
        }
        await #expect(throws: ServiceEndedEarly.self) {
            try await withService { (_: @Sendable (Int) -> Void) in
            } _: { _ in
                Issue.record("The body ran before readiness")
            }
        }
    }
}
