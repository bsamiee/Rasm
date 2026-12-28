internal import CoreGraphics
internal import CustomDump
internal import Encoding
internal import Fixtures
internal import Synchronization
internal import TestSupport
internal import Testing

@testable internal import WindowServer

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.timeLimit(.minutes(1))) struct CaptureTurnsTests {
    @Test func aSlowPermissionCheckKeepsEveryCaptureBackUntilItsPauseEnds() async throws {
        let clock = HeldClock { _ in try await Task.waitForCancellation() }
        let checkTime = Mutex(Duration.milliseconds(600))
        let sent = Mutex<[[CGWindowID]]>([])
        let image = try CGImage.drawn(width: 60, height: 40)
        let window = WindowRecord(id: 10, ownerPID: 50, bounds: CGRect(x: 0, y: 0, width: 60, height: 40))
        let connection = try ServerConnection(transport: ServerTransport(windows: { _, selection, _, _ in [window].filter { selection == .all || selection == .ids([$0.id]) } }))
        defer { await connection.finish() }
        let turns = CaptureTurns(clock: clock) { clock.advance(by: checkTime.withLock(\.self)) }
        var service = CaptureService(connection: connection, method: .backingStore, rejectsTransparentBackingStore: false, turns: turns)
        service.source = WindowCaptureSource(
            backingStore: { windows, _, _ in
                sent.withLock { $0.append(windows) }
                return [image]
            }, screenCaptureKit: { _, _, _ throws(WindowServerError) in throw .absent }, markTransient: { _ in })
        let capture = { [service] () async -> Result<CGWindowID, WindowServerError> in await Result { () async throws(WindowServerError) in try await service.captureWindow(window.id).windowID } }

        let stalled = await capture()
        checkTime.withLock { time in time = .zero }
        clock.advance(by: .seconds(29))
        let early = await capture()
        let held = sent.withLock(\.self)
        clock.advance(by: .seconds(1))
        let resumed = await capture()

        expectNoDifference([stalled, early, resumed], [.failure(.circuitOpen(retryAfter: .seconds(30))), .failure(.circuitOpen(retryAfter: .seconds(1))), .success(window.id)])
        expectNoDifference([held, sent.withLock(\.self)], [[], [[window.id]]])
    }

    @Test func eachSlowCheckInARowDoublesThePauseUntilOneCaptureGoesThrough() async {
        let clock = HeldClock { _ in try await Task.waitForCancellation() }
        let checkTime = Mutex(Duration.seconds(1))
        let turns = CaptureTurns(policy: CaptureTurns.Policy(pause: .seconds(30) ... .seconds(100)), clock: clock) { clock.advance(by: checkTime.withLock(\.self)) }
        let attempt = { (time: Duration) async -> Result<Int, WindowServerError> in
            checkTime.withLock { held in held = time }
            let outcome = await Result { () async throws(WindowServerError) -> Int in try await turns.take { 1 } }
            clock.advance(by: .seconds(100))
            return outcome
        }
        let outcomes = await [attempt(.seconds(1)), attempt(.seconds(1)), attempt(.seconds(1)), attempt(.seconds(1)), attempt(.zero), attempt(.seconds(1))]
        let paused = { (seconds: Int) -> Result<Int, WindowServerError> in .failure(.circuitOpen(retryAfter: .seconds(seconds))) }
        expectNoDifference(outcomes, [paused(30), paused(60), paused(100), paused(100), .success(1), paused(30)])
    }

    @Test func aCaptureThatDoesNotReturnTurnsOthersAwayUntilItAnswers() async throws {
        let (pauses, pause) = Call<Duration, Void>.held()
        let (captures, capture) = Call<Int, Int>.held()
        let turns = CaptureTurns(clock: HeldClock(pause: pause)) {}
        let stuck = Task {
            await Result { () async throws(WindowServerError) -> Int in
                try await turns.take { () async throws(WindowServerError) -> Int in try await WindowServerError.catching { try await capture(1) } }
            }
        }
        let running = try #require(await captures.first { _ in true })
        let waiting = Task.immediate { await Result { () async throws(WindowServerError) -> Int in try await turns.take { 2 } } }
        let limit = try #require(await pauses.first { call in call.input == turns.policy.slowCapture })
        limit.answer()
        let queued = await waiting.value
        let next = await Result { () async throws(WindowServerError) -> Int in try await turns.take { 3 } }
        running.answer(1)
        let answered = await stuck.value
        let after = await Result { () async throws(WindowServerError) -> Int in try await turns.take { 4 } }

        let refusal = Result<Int, WindowServerError>.failure(.circuitOpen(retryAfter: .seconds(30)))
        expectNoDifference([queued, next, answered, after], [refusal, refusal, .success(1), .success(4)])
    }

    @Test func aCancelledRequestGivesItsPlaceToTheNext() async throws {
        let clock = HeldClock { _ in try await Task.waitForCancellation() }
        let (captures, capture) = Call<Int, Int>.held()
        let turns = CaptureTurns(clock: clock) {}
        let request = { @Sendable (number: Int) async -> Result<Int, WindowServerError> in
            await Result { () async throws(WindowServerError) -> Int in
                try await turns.take { () async throws(WindowServerError) -> Int in try await WindowServerError.catching { try await capture(number) } }
            }
        }
        let first = Task { await request(1) }
        var sent = captures.makeAsyncIterator()
        let running = try #require(await sent.next())
        let cancelled = Task.immediate { await request(2) }
        let last = Task.immediate { await request(3) }
        cancelled.cancel()
        let left = await cancelled.value
        running.answer(1)
        let following = try #require(await sent.next())
        following.answer(3)

        expectNoDifference(following.input, 3)
        let outcomes = await [first.value, left, last.value]
        expectNoDifference(outcomes, [.success(1), .failure(.cancelled), .success(3)])
    }
}
