internal import Synchronization
internal import Tagged
internal import TestSupport
internal import Testing

@testable internal import Rendering

// --- [TESTS] ---------------------------------------------------------------------------

struct FrameDeadlineTests {
    private static let late = RenderingError.renderTimedOut(.seconds(3))

    @Test func endsEveryWaitWhenAFrameIsNeverAnswered() async throws {
        let frames = Frames(depth: 2)
        let (head, behind) = (try frames.send(), try frames.send())
        let executor = ManualExecutor()
        let waiter = Task(executorPreference: executor) { try await frames.schedule.acquire() }
        executor.runUntilIdle()
        frames.time.advance(by: .seconds(3))
        executor.runUntilIdle()
        #expect(frames.results == [head: [Self.late], behind: [.ringFaulted(head)]])
        #expect(frames.signalCount == 2, "Another queue waits for a frame nobody waits for")
        await #expect(throws: Self.late) { try await waiter.value }
        await #expect(throws: Self.late) { try await frames.recover() }
    }

    @Test func keepsTheSlotsAndResourcesOfFramesTheGPUMayStillRun() throws {
        let frames = Frames()
        _ = try (0..<2).map { _ in try frames.send() }
        frames.time.advance(by: .seconds(60))
        #expect(throws: Self.late) { try frames.schedule.tryAcquire() }
        #expect(frames.schedule.inFlightCount == 2)
        #expect(frames.retiredCount == 0)
    }

    @Test func sendsNothingFromAnyRingWhileOneWaits() throws {
        let stuck = Frames()
        let other = Frames(sharing: stuck)
        let head = try stuck.send()
        let slot = try #require(try other.schedule.tryAcquire())
        stuck.time.advance(by: .seconds(3))
        #expect(throws: Self.late) { try other.send() }
        #expect(throws: Self.late) { try other.schedule.begin(on: slot, answer: { _, _ in }) }
        stuck.finish(head)
        #expect(try other.schedule.tryAcquire() != nil)
    }

    @Test(arguments: [nil, 3]) func takesWorkAgainOnceTheLateAnswerArrives(_ driver: Int?) async throws {
        let frames = Frames()
        let head = try frames.send()
        frames.time.advance(by: .seconds(10))
        frames.finish(head, driver)
        #expect(frames.results == [head: [Self.late]], "A late answer changed what the caller was told")
        #expect(frames.signalCount == 1)
        #expect(frames.retiredCount == 1)
        try await frames.recover()
        #expect(try frames.schedule.tryAcquire() != nil)
    }

    @Test func givesEachFrameItsWholeLimitOnceItIsTheOldest() throws {
        let frames = Frames()
        let ids = try (0..<3).map { _ in try frames.send() }
        ids.forEach { id in
            frames.time.advance(by: .milliseconds(2_900))
            frames.finish(id)
        }
        #expect(frames.results == Dictionary(uniqueKeysWithValues: ids.map { ($0, [nil]) }))
    }

    @Test func givesTheOldestNoTimeForALaterFrameThatEndsFirst() throws {
        let frames = Frames()
        let (head, behind) = (try frames.send(), try frames.send())
        frames.time.advance(by: .milliseconds(2_900))
        frames.finish(behind)
        frames.time.advance(by: .milliseconds(100))
        #expect(frames.results[head] == [Self.late])
    }

    @Test func holdsOneTimerForAnyNumberOfFramesAndNoneWhenIdle() throws {
        let frames = Frames()
        try (0..<1_000).forEach { _ in
            frames.finish(try frames.send())
            frames.time.advance(by: .milliseconds(8))
        }
        #expect(frames.time.pendingCount == 1)
        frames.time.advance(by: .seconds(6))
        #expect(frames.time.pendingCount == 0)
        let head = try frames.send()
        frames.time.advance(by: .seconds(3))
        #expect(frames.results[head] == [Self.late])
    }
}
