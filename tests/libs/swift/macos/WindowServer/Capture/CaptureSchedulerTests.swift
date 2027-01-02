internal import Concurrency
internal import CoreGraphics
internal import CustomDump
internal import Encoding
internal import Fixtures
internal import Privacy
internal import Processes
internal import Synchronization
internal import TestSupport
internal import Testing

@testable internal import WindowServer

// --- [FIXTURES] ------------------------------------------------------------------------

private func take(_ number: Int, of scheduler: CaptureScheduler, _ capture: (@Sendable (Int) async throws -> Int)? = nil) async -> Result<Int, WindowServerError> {
    await Result { () async throws(WindowServerError) in
        try await scheduler.withCapture { () async throws(WindowServerError) in try await WindowServerError.catching { try await capture?(number) ?? number } }
    }
}

private func paused(_ seconds: Int) -> Result<Int, WindowServerError> { .failure(.circuitOpen(retryAfter: .seconds(seconds))) }

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.timeLimit(.minutes(1))) struct CaptureSchedulerTests {

    // --- [PERMISSION_CHECKS]

    @Test func eachSlowCheckInARowDoublesThePauseUntilOneCaptureGoesThrough() async {
        let clock = HeldClock.stopped
        let checkTime = Mutex(Duration.zero)
        let scheduler = CaptureScheduler(policy: CaptureScheduler.Policy(pause: .seconds(30) ... .seconds(100)), clock: clock) { clock.advance(by: checkTime.withLock(\.self)) }
        func attempt(taking time: Duration, after rest: Duration) async -> Result<Int, WindowServerError> {
            checkTime.withLock { $0 = time }
            clock.advance(by: rest)
            return await take(1, of: scheduler)
        }
        let outcomes = await [
            attempt(taking: .seconds(1), after: .zero), attempt(taking: .zero, after: .seconds(29)), attempt(taking: .seconds(1), after: .seconds(1)),
            attempt(taking: .seconds(1), after: .seconds(60)), attempt(taking: .seconds(1), after: .seconds(100)), attempt(taking: .zero, after: .seconds(100)),
            attempt(taking: .seconds(1), after: .seconds(5))
        ]
        expectNoDifference(outcomes, [paused(30), paused(1), paused(60), paused(100), paused(100), .success(1), paused(30)])
    }

    @Test func aGrantIsReadForTheCallerThatNeedsItWhateverTheLastCheckFound() async throws {
        let clock = HeldClock.stopped
        let (checks, readings) = (Recorded<Void>(), Recorded<Void>())
        let scheduler = CaptureScheduler(clock: clock) { checks.append(()) }
        func require(_ missing: PrivacyError?) async throws(WindowServerError) {
            clock.advance(by: .seconds(1))
            try await scheduler.requireAccess {
                readings.append(())
                return missing
            }
        }
        let first = await take(1, of: scheduler)
        await #expect(throws: WindowServerError.privacy(.unavailable(.screenCapture))) { try await require(.unavailable(.screenCapture)) }
        try await require(nil)
        let second = await take(2, of: scheduler)
        expectNoDifference([first, second], [.success(1), .success(2)])
        expectNoDifference([checks.elements.count, readings.elements.count], [1, 2])
    }

    // --- [CAPTURES]

    @Test func aCaptureThatDoesNotReturnTurnsOthersAwayUntilItAnswers() async throws {
        let (pauses, pause) = Call<Duration, Void>.held()
        let (captures, capture) = Call<Int, Int>.held()
        let scheduler = CaptureScheduler(clock: HeldClock(pause: pause)) {}
        async let stuck = take(1, of: scheduler, capture)
        let running = try await captures.requireFirst()
        let waiting = Task.immediate { await take(2, of: scheduler) }
        let limit = try #require(await pauses.first { call in call.input == scheduler.policy.slowCapture })
        limit.answer()
        let queued = await waiting.value
        let next = await take(3, of: scheduler)
        running.answer(1)
        let answered = await stuck
        let after = await take(4, of: scheduler)
        expectNoDifference([queued, next, answered, after], [paused(30), paused(30), .success(1), .success(4)])
    }

    @Test func aCancelledRequestGivesItsPlaceToTheNext() async throws {
        let (captures, capture) = Call<Int, Int>.held()
        let scheduler = CaptureScheduler(clock: HeldClock.stopped) {}
        async let first = take(1, of: scheduler, capture)
        var sent = captures.makeAsyncIterator()
        let running = try await sent.requireNext()
        let cancelled = Task.immediate { await take(2, of: scheduler, capture) }
        let last = Task.immediate { await take(3, of: scheduler, capture) }
        cancelled.cancel()
        let left = await cancelled.value
        running.answer(1)
        let following = try await sent.requireNext()
        following.answer(3)
        let outcomes = await [first, left, last.value]
        expectNoDifference(following.input, 3)
        expectNoDifference(outcomes, [.success(1), .failure(.cancelled), .success(3)])
    }

    @Test func aWindowIsPicturedOnlyInItsTurnAndForTheProcessThatShowedIt() async throws {
        let checkTime = Mutex(Duration.seconds(1))
        let starts = Mutex<ArraySlice<UInt64>>([7])
        let (clock, sent) = (HeldClock.stopped, Recorded<[CGWindowID]>())
        let image = try CGImage.drawn(width: 60, height: 40)
        let window = WindowRecord(id: 10, ownerPID: 50, bounds: CGRect(x: 0, y: 0, width: 60, height: 40))
        let connection = try ServerConnection(
            transport: ServerTransport(processInstance: { pid in ProcessInstance(pid: pid, started: starts.withLock { held in held.popFirst() } ?? 7) }, windows: { _, _, _, _ in [window] }))
        defer { await connection.finish() }
        let scheduler = CaptureScheduler(clock: clock) { clock.advance(by: checkTime.withLock(\.self)) }
        var service = CaptureService(connection: connection, method: .backingStore, rejectsTransparentBackingStore: false, scheduler: scheduler)
        service.source = WindowCaptureSource(
            backingStore: { window, _, _ in
                sent.append([window])
                return image
            }, screenCaptureKit: { _, _, _ throws(WindowServerError) in throw .absent }, markTransient: { _ in })
        func captured() async -> Result<CGWindowID, WindowServerError> { await Result { [service] () async throws(WindowServerError) in try await service.captureWindow(window.id).windowID } }
        let stalled = await captured()
        checkTime.withLock { $0 = .zero }
        starts.withLock { $0 = [7, 8, 7, 7] }
        clock.advance(by: .seconds(30))
        let replaced = await captured()
        expectNoDifference(sent.elements, [])
        let shown = await captured()
        expectNoDifference([stalled, replaced, shown], [.failure(.circuitOpen(retryAfter: .seconds(30))), .failure(.noSuchProcess), .success(window.id)])
        expectNoDifference(sent.elements, [[window.id]])
    }
}
