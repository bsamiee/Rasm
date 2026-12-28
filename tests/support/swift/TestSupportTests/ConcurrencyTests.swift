internal import CustomDump
internal import Synchronization
internal import TestSupport
internal import Testing

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.timeLimit(.minutes(1))) struct ConcurrencyTests {
    private struct Refusal: Error, Equatable { let step: String }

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
        let untouched = log.withLock(\.self)
        executor.runUntilIdle()
        let suspended = log.withLock(\.self)
        reply.yield("answered")
        executor.release()
        await work.value
        let finished = log.withLock(\.self)
        expectNoDifference([untouched, suspended, finished], [[], ["started"], ["started", "answered"]])
    }

    // --- [CLOCK]

    @Test func aHeldClockReachesTheDeadlineOnceAnswered() async throws {
        let (pauses, pause) = Call<Duration, Void>.held()
        let clock = HeldClock(pause: pause)
        let start = clock.now
        let sleep = Task { try await clock.sleep(for: .seconds(5)) }
        let call = try #require(await pauses.first { _ in true })
        clock.advance(by: .seconds(2))
        let held = start.duration(to: clock.now)
        call.answer()
        try await sleep.value
        #expect(call.input == .seconds(5))
        let slept = start.duration(to: clock.now)
        #expect(held == .seconds(2))
        #expect(slept == .seconds(5))
    }

    @Test func aClockCancelledInItsPauseStaysWhereItWas() async {
        let (pauses, pause) = AsyncStream<Void>.makeStream()
        let clock = HeldClock { _ in _ = await pauses.first { _ in true } }
        let start = clock.now
        let sleep = Task.immediate { try await clock.sleep(for: .seconds(5)) }
        sleep.cancel()
        await #expect(throws: CancellationError.self) { try await sleep.value }
        #expect(start.duration(to: clock.now) == .zero)
        pause.finish()
    }

    // --- [SERVICE]

    @Test func aServiceEndsWithTheBodyThatThrows() async {
        let stopped = Mutex(false)
        let cancellation = AsyncStream<Void>.makeStream().stream
        await #expect(throws: Refusal(step: "body")) {
            try await withService { ready in
                ready(8_080)
                _ = await cancellation.first { _ in true }
                stopped.withLock { $0 = true }
            } _: { port in
                #expect(port == 8_080)
                throw Refusal(step: "body")
            }
        }
        let isStopped = stopped.withLock(\.self)
        #expect(isStopped)
    }

    @Test func theBodyFailsWithItsOwnErrorWhenTheServiceFailsToo() async {
        let cancellation = AsyncStream<Void>.makeStream().stream
        await #expect(throws: Refusal(step: "body")) {
            try await withService { ready in
                ready(())
                _ = await cancellation.first { _ in true }
                throw Refusal(step: "close")
            } _: { () in
                throw Refusal(step: "body")
            }
        }
    }

    @Test func aServiceThatDiesEndsTheBodyWaitingForIt() async {
        let (deaths, death) = AsyncStream<Void>.makeStream()
        await #expect(throws: Refusal(step: "socket")) {
            try await withService { ready in
                ready(())
                _ = await deaths.first { _ in true }
                throw Refusal(step: "socket")
            } _: { () in
                death.yield()
                _ = await AsyncStream<Void>.makeStream().stream.first { _ in true }
                try Task.checkCancellation()
            }
        }
    }

    @Test func aServiceThatNeverGetsReadyThrowsItsOwnError() async {
        await #expect(throws: Refusal(step: "bind")) {
            try await withService { (_: @Sendable (Int) -> Void) in
                throw Refusal(step: "bind")
            } _: { _ in
            }
        }
        await #expect(throws: ServiceEndedEarly.self) {
            try await withService { (_: @Sendable (Int) -> Void) in
            } _: { _ in
            }
        }
    }
}
