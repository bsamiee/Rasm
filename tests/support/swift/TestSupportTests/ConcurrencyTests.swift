internal import Concurrency
internal import CustomDump
internal import Foundation
internal import Synchronization
internal import Testing

@testable internal import TestSupport

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.timeLimit(.minutes(1))) struct ConcurrencyTests {
    private enum Interruption: CaseIterable, Codable { case cancelled, dropped, refused }

    // --- [SCOPE_AND_EXECUTOR]

    @Test(.temporaryFolder) func aChildLosesItsBorrowWhenTheCaseReleasesTheResource() async throws {
        let outer = try TemporaryFolder.current.url
        let release = Deferred<Void, Never>()
        let child = Mutex<Task<Bool, Never>?>(nil)
        let test = try #require(Test.current)
        let result = await Result {
            try await Scoped<TemporaryFolder>(outer).provideScope(for: test, testCase: Test.Case.current) {
                let inner = try TemporaryFolder.current.url
                let borrow = Task.immediate {
                    #expect(TemporaryFolder.held?.url == inner)
                    _ = await release.wait()
                    return TemporaryFolder.held == nil
                }
                child.withLock { $0 = borrow }
            }
        }
        release.resolve()
        let revoked = await child.withLock(\.self)?.value
        try result.get()
        #expect(revoked == true)
        #expect(try TemporaryFolder.current.url == outer)
    }

    @Test(arguments: [true, false]) func releaseForwardsPendingAndFutureJobs(answerBeforeRelease: Bool) async {
        let executor = ManualExecutor()
        let log = Recorded<String>()
        let reply = Deferred<Void, Never>()
        let work = Task(executorPreference: executor) {
            log.append("started")
            _ = await reply.wait()
            log.append("answered")
        }
        let untouched = log.elements
        executor.runUntilIdle()
        let suspended = log.elements
        let steps: [@Sendable () -> Void] = [{ reply.resolve() }, executor.release]
        (answerBeforeRelease ? steps : steps.reversed()).forEach { step in step() }
        await work.value
        #expect(executor.pending == nil)
        expectNoDifference([untouched, suspended, log.elements], [[], ["started"], ["started", "answered"]])
    }

    // --- [CLOCK_AND_CALLS]

    @Test func aHeldClockMovesForwardAndOnlyWhenItsPauseReturns() async throws {
        let (pauses, pause) = Call<Duration, Void>.held()
        var pending = pauses.makeAsyncIterator()
        let clock = HeldClock(pause: pause)
        let start = clock.now
        try await clock.sleep(until: start, tolerance: nil)
        try await clock.sleep(until: start - .seconds(1), tolerance: nil)
        #expect(clock.now == start)

        async let overtaken: Void = clock.sleep(for: .seconds(5))
        let first = try #require(await pending.next())
        #expect(first.input == .seconds(5))
        clock.advance(by: .seconds(7))
        first.answer()
        try await overtaken
        #expect(start.duration(to: clock.now) == .seconds(7))

        async let refused = Result { try await clock.sleep(for: .seconds(1)) }
        try #require(await pending.next()).refuse(Refusal("pause"))
        let failed = await refused
        #expect(throws: Refusal("pause")) { try failed.get() }

        let cancelled = Task { try await clock.sleep(for: .seconds(5)) }
        let unanswered = try #require(await pending.next())
        cancelled.cancel()
        unanswered.answer()
        await #expect(throws: CancellationError.self) { try await cancelled.value }
        #expect(start.duration(to: clock.now) == .seconds(7))
    }

    @Test(arguments: Interruption.allCases) private func anInterruptedRequestEndsBeforeALateAnswer(_ interruption: Interruption) async throws {
        let (requests, read) = Call<Int, String>.held()
        let reply = Deferred<String, any Error>()
        let executor = ManualExecutor()
        let waiter = Task<Void, Never>(executorPreference: executor) { reply.resolve(with: await Result { try await read(7) }) }
        defer {
            waiter.cancel()
            executor.release()
            await waiter.value
        }
        executor.runUntilIdle()
        var request = await requests.first { _ in true }
        #expect(request?.input == 7)
        switch interruption {
        case .cancelled: waiter.cancel()
        case .dropped: request = nil
        case .refused: request?.refuse(Refusal("socket"))
        }
        executor.runUntilIdle()
        let result = reply.result
        request?.answer("late")
        let response = try #require(result)
        switch interruption {
        case .cancelled, .dropped: #expect(throws: CancellationError.self) { try response.get() }
        case .refused: #expect(throws: Refusal("socket")) { try response.get() }
        }
    }

    // --- [SERVICE]

    @Test(arguments: [true, false]) func aServiceClosesBeforeItsBodyReturns(succeeds: Bool) async throws {
        let answer: Result<Int, Refusal> = succeeds ? .success(8_080) : .failure(Refusal("body"))
        let closing = Deferred<Void, Never>()
        let release = Deferred<Void, Never>()
        let returned = Atomic(false)
        async let response: Result<Int, any Error> = Result {
            defer { returned.store(true, ordering: .releasing) }
            return try await withService { ready in
                ready(8_080)
                ready(8_081)
                _ = await Result(catching: Task.waitForCancellation)
                closing.resolve()
                _ = await release.wait()
            } _: { port in
                #expect(port == 8_080)
                return try answer.get()
            }
        }
        defer { release.resolve() }
        try await closing.value()
        #expect(returned.load(ordering: .acquiring) == false)
        release.resolve()
        let outcome = await response
        switch answer {
        case .success(let port): #expect(try outcome.get() == port)
        case .failure(let refusal): #expect(throws: refusal) { try outcome.get() }
        }
    }

    @Test func aFailedCloseReachesTheCallerAndNeverHidesTheFailureOfItsBody() async throws {
        func serve(_ answer: Result<Int, Refusal>) async throws -> Int {
            try await withService { ready in
                ready(())
                _ = await Result(catching: Task.waitForCancellation)
                throw Refusal("close")
            } _: { () in
                try answer.get()
            }
        }
        await #expect(throws: Refusal("close")) { try await serve(.success(1)) }
        await withKnownIssue {
            await #expect(throws: Refusal("body")) { try await serve(.failure(Refusal("body"))) }
        } matching: { issue in
            issue.error as? Refusal == Refusal("close") && issue.comments == ["Case cleanup failed"]
        }
    }

    @Test func aServiceThatEndsFirstEndsItsBody() async throws {
        await #expect(throws: Refusal("socket")) {
            let request = Deferred<Void, Never>()
            try await withService { ready in
                ready(())
                _ = await request.outcome()
                throw Refusal("socket")
            } _: { () in
                request.resolve()
                try await Task.waitForCancellation()
            }
        }
        await #expect(throws: Refusal("bind")) {
            try await withService { (_: @Sendable (Int) -> Void) in
                throw Refusal("bind")
            } _: { _ in
                Issue.record("Body ran")
            }
        }
        await #expect(throws: ServiceEndedEarly.self) {
            try await withService { (_: @Sendable (Int) -> Void) in
            } _: { _ in
                Issue.record("Body ran")
            }
        }
    }

    @Test func cancellingTheCallerClosesTheService() async throws {
        let entered = Deferred<Void, Never>()
        let closed = Atomic(false)
        let caller = Task<Void, any Error> {
            try await withService { ready in
                ready(())
                _ = await Result(catching: Task.waitForCancellation)
                closed.store(true, ordering: .releasing)
                try Task.checkCancellation()
            } _: { () in
                entered.resolve()
                try await Task.waitForCancellation()
            }
        }
        try await entered.value()
        caller.cancel()
        await #expect(throws: CancellationError.self) { try await caller.value }
        #expect(closed.load(ordering: .acquiring) == true)
    }
}
