internal import CustomDump
internal import Tagged
internal import TestSupport
internal import Testing

@testable internal import Rendering

// --- [TESTS] ---------------------------------------------------------------------------

struct FrameDeadlineTests {

    // --- [TIMEOUTS]

    @Test func endsEveryWaitWhenAFrameIsNeverAnswered() async throws {
        let frames = Frames(depth: 2)
        let (head, behind) = (try frames.send(), try frames.send())
        let executor = ManualExecutor()
        defer { executor.release() }
        let waiter = Task(executorPreference: executor) { try await frames.schedule.acquire() }
        executor.runUntilIdle()
        frames.time.advance(by: GPU.commandLimit)
        executor.runUntilIdle()
        #expect(frames.record.answers == [.init(head, Frames.timeout), .init(behind, .ringFaulted(head))])
        #expect(frames.record.signaled == [head, behind], "Another queue waits for a frame nobody waits for")
        await #expect(throws: Frames.timeout) { try await waiter.value }
        await #expect(throws: Frames.timeout) { try await frames.recover() }
    }

    @Test func keepsTheSlotsAndResourcesOfFramesTheGPUMayStillRun() throws {
        let frames = Frames()
        try (0..<2).forEach { _ in _ = try frames.send() }
        frames.time.advance(by: .seconds(60))
        #expect(throws: Frames.timeout) { try frames.schedule.tryAcquire() }
        #expect(frames.schedule.inFlightCount == 2)
        #expect(frames.record.retired == [])
    }

    @Test func sendsNothingFromAnyRingWhileOneWaits() throws {
        let stuck = Frames()
        let other = Frames(sharing: stuck)
        let head = try stuck.send()
        let slot = try #require(try other.schedule.tryAcquire())
        stuck.time.advance(by: GPU.commandLimit)
        #expect(throws: Frames.timeout) { try other.send() }
        #expect(throws: Frames.timeout) { try other.begin(on: slot) }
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
        #expect(frames.record == .init(answers: [.init(head, Frames.timeout)], signaled: [head], retired: [head]), "A late answer changed what the caller was told")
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
        frames.time.advance(by: GPU.commandLimit * 2)
        #expect(frames.time.pendingCount == 0)
        let head = try frames.send()
        frames.time.advance(by: GPU.commandLimit)
        #expect(frames.record.answers.last == .init(head, Frames.timeout))
    }

    // --- [ARRIVALS]

    @Test(arguments: [(GPU.commandLimit - .milliseconds(1), RenderingError?.none), (GPU.commandLimit, Frames.timeout)]) func anAnswerIsLateByTheTimeItArrivesWhetherOrNotATimerFired(
        elapsed: Duration, failure: RenderingError?
    ) throws {
        let frames = Frames(depth: 1)
        let head = try frames.send()
        frames.time.elapse(elapsed)
        frames.finish(head)
        frames.time.advance(by: .zero)
        expectNoDifference(frames.record, .init(answers: [.init(head, failure)], signaled: [head], retired: [head]))
    }

    @Test(arguments: [(GPU.commandLimit - .seconds(1), RenderingError?.none), (GPU.commandLimit, Frames.timeout)]) func aFrameThatAnsweredKeepsItsVerdictWhileItsSenderPublishes(
        elapsed: Duration, failure: RenderingError?
    ) throws {
        let frames = Frames(depth: 1)
        let head = try frames.send(publishing: true)
        frames.time.elapse(elapsed)
        frames.finish(head)
        frames.finish(head, 4)
        frames.time.advance(by: GPU.commandLimit + .seconds(1))
        expectNoDifference(frames.record, failure.map { Frames.Record(answers: [.init(head, $0)], signaled: [head]) } ?? .init())
        #expect(frames.schedule.inFlightCount == 1)
        let other = Frames(sharing: frames)
        other.finish(try other.send())
        frames.schedule.published(head)
        expectNoDifference(frames.record, .init(answers: [.init(head, failure)], signaled: [head], retired: [head]))
    }

    @Test(arguments: [GPU.commandLimit - .seconds(1), GPU.commandLimit]) func aFollowerThatAnswersFirstLeavesTheHeadItsOwnDeadline(elapsed: Duration) async throws {
        let frames = Frames(depth: 2)
        let (head, next) = (try frames.send(), try frames.send())
        frames.time.elapse(elapsed)
        frames.finish(next)
        frames.time.advance(by: GPU.commandLimit - elapsed)
        let told = Frames.Record(answers: [.init(head, Frames.timeout), .init(next, .ringFaulted(head))], signaled: [head, next])
        expectNoDifference(frames.record, told)
        #expect(frames.schedule.inFlightCount == 2)
        await #expect(throws: Frames.timeout) { try await frames.schedule.drained() }
        frames.finish(head)
        expectNoDifference(frames.record, .init(answers: told.answers, signaled: told.signaled, retired: [head, next]))
    }

    @Test func theNextHeadGetsAWholeIntervalFromTheAnswerBeforeIt() throws {
        let frames = Frames()
        let (head, next) = (try frames.send(), try frames.send())
        let tick = Duration.milliseconds(1)
        frames.time.elapse(GPU.commandLimit - tick)
        frames.finish(head)
        frames.time.advance(by: tick)
        #expect(frames.time.pendingCount == 1)
        frames.time.advance(by: GPU.commandLimit - tick * 2)
        #expect(frames.record.answers == [.init(head)])
        frames.time.advance(by: tick)
        #expect(frames.record.answers == [.init(head), .init(next, Frames.timeout)])
    }

    @Test func aLateHeadAndItsFollowerCountAsOneHang() throws {
        let frames = Frames(depth: 2)
        let (head, next) = (try frames.send(), try frames.send())
        frames.time.elapse(GPU.commandLimit)
        frames.finish(head)
        let told = [Frames.Answer(head, Frames.timeout), .init(next, .ringFaulted(head))]
        expectNoDifference(frames.record, .init(answers: told, signaled: [head, next], retired: [head]))
        frames.finish(next)
        frames.time.advance(by: .zero)
        expectNoDifference(frames.record, .init(answers: told, signaled: [head, next], retired: [head, next]))
        let other = Frames(sharing: frames)
        let last = try other.send()
        frames.time.advance(by: GPU.commandLimit)
        other.finish(last)
        #expect(throws: RenderingError.suspended(for: .seconds(60) - GPU.commandLimit)) { try Frames(sharing: frames).schedule.tryAcquire() }
    }
}
