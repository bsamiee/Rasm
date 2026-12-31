internal import CustomDump
internal import Tagged
internal import TestSupport
internal import Testing

@testable internal import Rendering

// --- [FIXTURES] ------------------------------------------------------------------------

private let late = RenderingError.renderTimedOut(.seconds(3))

// --- [TESTS] ---------------------------------------------------------------------------

struct FrameDeadlineTests {

    // --- [TIMEOUTS]

    @Test func endsEveryWaitWhenAFrameIsNeverAnswered() async throws {
        let frames = Frames(depth: 2)
        let (head, behind) = (try frames.send(), try frames.send())
        let executor = ManualExecutor()
        let waiter = Task(executorPreference: executor) { try await frames.schedule.acquire() }
        executor.runUntilIdle()
        frames.time.advance(by: .seconds(3))
        executor.runUntilIdle()
        #expect(frames.record.answers == [.init(head, late), .init(behind, .ringFaulted(head))])
        #expect(frames.record.signaled == [head, behind], "Another queue waits for a frame nobody waits for")
        await #expect(throws: late) { try await waiter.value }
        await #expect(throws: late) { try await frames.recover() }
    }

    @Test func keepsTheSlotsAndResourcesOfFramesTheGPUMayStillRun() throws {
        let frames = Frames()
        try (0..<2).forEach { _ in _ = try frames.send() }
        frames.time.advance(by: .seconds(60))
        #expect(throws: late) { try frames.schedule.tryAcquire() }
        #expect(frames.schedule.inFlightCount == 2)
        #expect(frames.record.retired == [])
    }

    @Test func sendsNothingFromAnyRingWhileOneWaits() throws {
        let stuck = Frames()
        let other = Frames(sharing: stuck)
        let head = try stuck.send()
        let slot = try #require(try other.schedule.tryAcquire())
        stuck.time.advance(by: .seconds(3))
        #expect(throws: late) { try other.send() }
        #expect(throws: late) { try other.begin(on: slot) }
        other.schedule.release(slot)
        stuck.finish(head)
        #expect(other.schedule.freeSlots == [1, 2, slot])
        #expect(try other.schedule.tryAcquire() == 1)
    }

    @Test(arguments: [nil, 3]) func takesWorkAgainOnceTheLateAnswerArrives(_ driver: Int?) async throws {
        let frames = Frames()
        let head = try frames.send()
        frames.time.advance(by: .seconds(10))
        frames.finish(head, driver)
        #expect(frames.record.answers == [.init(head, late)], "A late answer changed what the caller was told")
        #expect(frames.record.signaled == [head])
        #expect(frames.record.retired == [head])
        try await frames.recover()
        #expect(frames.schedule.freeSlots == [1, 2, 0])
        #expect(try frames.schedule.tryAcquire() == 1)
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
        #expect(frames.record.answers.last == .init(head, late))
    }

    // --- [ARRIVALS]

    @Test(arguments: [(2_999, nil), (3_000, late)] as [(Int, RenderingError?)]) func anAnswerIsLateByTheTimeItArrivesWhetherOrNotATimerFired(milliseconds: Int, failure: RenderingError?) throws {
        let frames = Frames(depth: 1)
        let head = try frames.send()
        frames.time.elapse(.milliseconds(milliseconds))
        frames.finish(head)
        frames.time.advance(by: .zero)
        expectNoDifference(frames.record, .init(answers: [.init(head, failure)], signaled: [head], retired: [head]))
    }

    @Test(arguments: [(2, nil), (3, late)] as [(Int, RenderingError?)]) func aFrameThatAnsweredKeepsItsVerdictWhileItsSenderPublishes(seconds: Int, failure: RenderingError?) throws {
        let frames = Frames(depth: 1)
        let head = try frames.send(publishing: true)
        frames.time.elapse(.seconds(seconds))
        frames.finish(head)
        frames.finish(head, 4)
        frames.time.advance(by: .seconds(4))
        expectNoDifference(frames.record, failure == nil ? .init() : .init(answers: [.init(head, failure)], signaled: [head]))
        #expect(frames.schedule.inFlightCount == 1)
        let other = Frames(sharing: frames)
        other.finish(try other.send())
        frames.schedule.published(head)
        expectNoDifference(frames.record, .init(answers: [.init(head, failure)], signaled: [head], retired: [head]))
    }

    @Test(arguments: [2, 3]) func aFollowerThatAnswersFirstLeavesTheHeadItsOwnDeadline(seconds: Int) async throws {
        let frames = Frames(depth: 2)
        let (head, next) = (try frames.send(), try frames.send())
        frames.time.elapse(.seconds(seconds))
        frames.finish(next)
        frames.time.advance(by: .seconds(3 - seconds))
        let told = Frames.Record(answers: [.init(head, late), .init(next, .ringFaulted(head))], signaled: [head, next])
        expectNoDifference(frames.record, told)
        #expect(frames.schedule.inFlightCount == 2)
        await #expect(throws: late) { try await frames.schedule.drained() }
        frames.finish(head)
        expectNoDifference(frames.record, .init(answers: told.answers, signaled: told.signaled, retired: [head, next]))
    }

    @Test func theNextHeadGetsAWholeIntervalFromTheAnswerBeforeIt() throws {
        let frames = Frames()
        let (head, next) = (try frames.send(), try frames.send())
        frames.time.elapse(.milliseconds(2_999))
        frames.finish(head)
        frames.time.advance(by: .milliseconds(1))
        #expect(frames.time.pendingCount == 1)
        frames.time.advance(by: .milliseconds(2_998))
        #expect(frames.record.answers == [.init(head)])
        frames.time.advance(by: .milliseconds(1))
        #expect(frames.record.answers == [.init(head), .init(next, late)])
    }

    @Test func aLateHeadAndItsFollowerCountAsOneHang() throws {
        let frames = Frames(depth: 2)
        let (head, next) = (try frames.send(), try frames.send())
        frames.time.elapse(.seconds(3))
        frames.finish(head)
        let told = [Frames.Answer(head, late), .init(next, .ringFaulted(head))]
        expectNoDifference(frames.record, .init(answers: told, signaled: [head, next], retired: [head]))
        frames.finish(next)
        frames.time.advance(by: .zero)
        expectNoDifference(frames.record, .init(answers: told, signaled: [head, next], retired: [head, next]))
        let other = Frames(sharing: frames)
        let last = try other.send()
        frames.time.advance(by: .seconds(3))
        other.finish(last)
        #expect(throws: RenderingError.suspended(for: .seconds(57))) { try Frames(sharing: frames).schedule.tryAcquire() }
    }
}
