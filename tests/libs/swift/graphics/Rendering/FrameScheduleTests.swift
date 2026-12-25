internal import Concurrency
internal import Dispatch
internal import Foundation
internal import Synchronization
internal import Tagged
internal import TestSupport
internal import Testing

@testable internal import Rendering

// --- [TESTS] ---------------------------------------------------------------------------

struct FrameScheduleTests {
    @Test func servesWaitersInOrderAndGivesACancelledWaitersSlotToTheNext() throws {
        let frames = Frames(depth: 1)
        let slot = try #require(try frames.schedule.tryAcquire())
        let executor = ManualExecutor()
        let served = Mutex<[Int]>([])
        let waiters = (0..<3).map { index in
            Task(executorPreference: executor) {
                let slot = try await frames.schedule.acquire()
                served.withLock { $0.append(index) }
                frames.schedule.release(slot)
            }
        }
        executor.runUntilIdle()
        frames.schedule.release(slot)
        #expect(try frames.schedule.tryAcquire() == nil, "A slot granted to a waiter was taken from it")
        waiters[0].cancel()
        executor.runUntilIdle()
        #expect(served.withLock { $0 } == [1, 2])
        #expect(try frames.schedule.tryAcquire() == slot)
    }

    @Test func reportsFramesInTheOrderTheyWereSent() throws {
        let frames = Frames()
        let (first, second) = (try frames.send(), try frames.send())
        frames.finish(second)
        #expect(frames.results.isEmpty && frames.schedule.completedThrough == 0)
        frames.finish(first)
        #expect(frames.results == [first: [nil], second: [nil]])
        #expect(frames.schedule.completedThrough == second)
    }

    @Test func aFailureTakesTheFramesBehindItAndNoneBefore() throws {
        let frames = Frames()
        let (before, failed, after) = (try frames.send(), try frames.send(), try frames.send())
        frames.finish(failed, 3)
        frames.finish(before)
        frames.finish(after)
        #expect(frames.results == [before: [nil], failed: [.submissionFailed(failed, NSError.gpu(3))], after: [.ringFaulted(failed)]])
    }

    @Test func aFrameThatFailsLetsTheQueuesWaitingForItGoOn() throws {
        let frames = Frames()
        let (failed, behind) = (try frames.send(), try frames.send())
        frames.finish(failed, 3)
        frames.finish(behind)
        #expect(frames.signalCount == 2)
    }

    @Test func takesNoFrameAfterAFailureUntilTheOthersEndedAndItIsCleared() async throws {
        let frames = Frames()
        let (running, failed) = (try frames.send(), try frames.send())
        frames.finish(failed, 3)
        #expect(throws: RenderingError.ringFaulted(failed)) { try frames.schedule.clearFault() }
        frames.finish(running)
        #expect(throws: RenderingError.ringFaulted(failed)) { try frames.schedule.tryAcquire() }
        try await frames.recover()
        #expect(try frames.schedule.tryAcquire() != nil)
    }

    @Test func isClosedBeforeAnybodyHearsOfTheFailure() async throws {
        let schedule = FrameSchedule(depth: 2, limit: .seconds(3), access: GPUAccess(scheduler: Time().scheduler))
        let answers = Mutex<[Result<Int?, RenderingError>]>([])
        let slots = try (0..<2).map { _ in try #require(try schedule.tryAcquire()) }
        let ids = try slots.map { slot in try schedule.begin(on: slot, answer: { _, _ in answers.withLock { $0.append(Result { () throws(RenderingError) in try schedule.tryAcquire() }) } }) }
        let executor = ManualExecutor()
        let waiter = Task(executorPreference: executor) { try await schedule.acquire() }
        executor.runUntilIdle()
        ids.forEach { id in schedule.complete(id, with: .init(start: 1, end: 2, error: NSError.gpu(3))) }
        executor.runUntilIdle()
        #expect(answers.withLock { $0 } == [.failure(.ringFaulted(ids[0])), .failure(.ringFaulted(ids[0]))])
        await #expect(throws: RenderingError.ringFaulted(ids[0])) { try await waiter.value }
    }

    @Test func neverRecoversOnceTheSystemRefusesTheProcess() async throws {
        let frames = Frames()
        let failed = try frames.send()
        let refusal = RenderingError.submissionFailed(failed, NSError.gpu(4))
        frames.finish(failed, 4)
        frames.time.advance(by: .seconds(86_400))
        await #expect(throws: refusal) { try await frames.recover() }
        #expect(throws: refusal) { try frames.schedule.tryAcquire() }
    }

    @Test func asksForAnotherQueueAfterAFailureOfUnknownReason() async throws {
        let frames = Frames()
        let failed = try frames.send()
        frames.finish(failed, 1_000)
        #expect(frames.schedule.fault?.reason == .internal)
        await #expect(throws: RenderingError.submissionFailed(failed, NSError.gpu(1_000))) { try await frames.recover() }
        #expect(throws: RenderingError.ringFaulted(failed)) { try frames.schedule.tryAcquire() }
    }

    @Test func closesEveryRingOnceTheProcessIsRefusedOnOne() throws {
        let access = GPUAccess(scheduler: Time().scheduler)
        let (refused, other) = (FrameSchedule(depth: 1, limit: .seconds(3), access: access), FrameSchedule(depth: 1, limit: .seconds(3), access: access))
        let slot = try #require(try refused.tryAcquire())
        let id = try refused.begin(on: slot, answer: { _, _ in })
        let error = NSError.gpu(4)
        refused.complete(id, with: .init(start: 0, end: 0, error: error))
        #expect(throws: RenderingError.submissionFailed(id, error)) { try other.tryAcquire() }
        let retired = Mutex(false)
        #expect(throws: RenderingError.submissionFailed(id, error)) { try other.begin(on: 0, answer: { _, _ in }, retire: { retired.withLock { $0 = true } }) }
        #expect(retired.withLock { $0 }, "A refused frame keeps its memory")
    }

    @Test(arguments: [2, 3, 11, 14]) func restsAfterASecondOffenseUntilTheFirstIsAMinuteOld(_ driver: Int) async throws {
        let frames = Frames()
        frames.finish(try frames.send(), driver)
        try await frames.recover()
        frames.time.advance(by: .seconds(20))
        frames.finish(try frames.send(), driver)
        await #expect(throws: RenderingError.suspended(for: .seconds(40))) { try await frames.recover() }
        #expect(throws: RenderingError.suspended(for: .seconds(40))) { try frames.schedule.tryAcquire() }
        frames.time.advance(by: .seconds(40))
        try await frames.recover()
        #expect(try frames.schedule.tryAcquire() != nil)
    }

    @Test func countsFramesLostToOneHangAsOneOffense() async throws {
        let frames = Frames()
        try (0..<3).map { _ in try frames.send() }.forEach { frames.finish($0, 3) }
        try await frames.recover()
        #expect(try frames.schedule.tryAcquire() != nil)
    }

    @Test func triesAgainOnceTheFramesHoldingItsMemoryHaveEnded() async throws {
        let frames = Frames()
        let refusal = RenderingError.unmet(.workingSet(bytes: 2, limit: 1))
        let running = try frames.send()
        let attempts = Mutex(0)
        let executor = ManualExecutor()
        let waiting = Task(executorPreference: executor) {
            try await frames.schedule.waitingForMemory(attempts: 3) { () async throws(RenderingError) in
                attempts.withLock { $0 += 1 }
                try RenderingError.require(frames.schedule.inFlightCount == 0, .workingSet(bytes: 2, limit: 1))
                return 7
            }
        }
        executor.runUntilIdle()
        #expect(attempts.withLock { $0 } == 1)
        frames.finish(running)
        executor.runUntilIdle()
        #expect(try await waiting.value == 7)
        await #expect(throws: refusal) { try await frames.schedule.waitingForMemory(attempts: 3) { () async throws(RenderingError) -> Int in throw refusal } }
    }

    @Test func takesTheNextPieceOfBlockingWorkWhicheverWayTheLastOneEnded() async throws {
        let schedule = Frames(depth: 1).schedule
        let queue = DispatchQueue(label: "FrameScheduleTests")
        await #expect(throws: RenderingError.metal4Unsupported) { try await schedule.run(on: queue) { () throws(RenderingError) in throw .metal4Unsupported } }
        try #require(schedule.inFlightCount == 0)
        await #expect(throws: RenderingError.cancelled) {
            try await withThrowingTaskGroup { group in
                group.addTask { try await schedule.run(on: queue) {} }
                group.cancelAll()
                try await group.waitForAll()
            }
        }
        #expect(try await schedule.run(on: queue) { 7 } == 7)
        #expect(try schedule.tryAcquire() == 0)
    }

    @Test func holdsACancelledCallerWhileItsWorkUsesItsMemory() async throws {
        let schedule = Frames(depth: 1).schedule
        let (started, start) = AsyncStream<Void>.makeStream()
        let writing = Mutex(true)
        let work = Task {
            try await schedule.run(on: DispatchQueue(label: "FrameScheduleTests")) {
                start.yield()
                Thread.sleep(forTimeInterval: 0.05)
                writing.withLock { $0 = false }
            }
        }
        _ = await started.first { _ in true }
        work.cancel()
        try await work.value
        #expect(!writing.withLock { $0 })
    }

    @Test func leavesBlockingWorkThatPassesItsLimit() async throws {
        let frames = Frames(depth: 1)
        let (started, start) = AsyncStream<Void>.makeStream()
        let ended = DispatchSemaphore(value: 0)
        let queue = DispatchQueue(label: "FrameScheduleTests")
        let work = Task {
            try await frames.schedule.run(on: queue) {
                start.yield()
                _ = ended.wait(timeout: .now() + .seconds(5))
            }
        }
        _ = await started.first { _ in true }
        frames.time.advance(by: .seconds(3))
        #expect(throws: RenderingError.renderTimedOut(.seconds(3))) { try frames.schedule.tryAcquire() }
        ended.signal()
        await #expect(throws: RenderingError.renderTimedOut(.seconds(3))) { try await work.value }
        await withCheckedContinuation { drained in queue.async { drained.resume() } }
        try await frames.recover()
        #expect(try frames.schedule.tryAcquire() == 0)
    }

    @Test(arguments: [5, 8]) func holdsNothingAgainstWorkThatWasDisplacedOrLackedMemory(_ driver: Int) async throws {
        let frames = Frames()
        frames.finish(try frames.send(), driver)
        try await frames.recover()
        frames.finish(try frames.send(), driver)
        try await frames.recover()
        #expect(try frames.schedule.tryAcquire() != nil)
    }
}
