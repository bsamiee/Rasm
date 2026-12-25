internal import Concurrency
internal import Foundation
internal import Synchronization
internal import Tagged
internal import TestSupport
internal import Testing

@testable internal import Rendering

// --- [FIXTURES] ------------------------------------------------------------------------

private final class Frames: Sendable {
    let clock = HeldClock()
    let schedule: FrameSchedule
    private let outcomes = Mutex<[GPUCommitMetrics.ID: RenderingError?]>([:])

    init(depth: Int = 3) { schedule = FrameSchedule(depth: depth, access: GPUAccess(clock: clock)) }

    var results: [GPUCommitMetrics.ID: RenderingError?] { outcomes.withLock { $0 } }

    func send() throws -> GPUCommitMetrics.ID {
        let slot = try #require(try schedule.tryAcquire(), "Every slot is taken")
        return try schedule.begin(on: slot) { [self] id, outcome in
            outcomes.withLock { held in
                switch outcome {
                case .success: held[id] = .some(nil)
                case .failure(let error): held[id] = error
                }
            }
        }
    }

    func finish(_ id: GPUCommitMetrics.ID, _ driver: Int? = nil) { schedule.complete(id, with: .init(start: 1, end: 2, error: driver.map(error))) }

    func error(_ driver: Int) -> NSError {
        let reason = NSError(domain: "IOGPUCommandQueueErrorDomain", code: driver)
        let command = NSError(domain: "MTL4CommandQueueErrorDomain", code: 1, userInfo: [NSUnderlyingErrorKey: reason])
        return NSError(domain: "MTL4CommandQueueErrorDomain", code: 1, userInfo: [NSUnderlyingErrorKey: command])
    }

    func recover() async throws {
        try await schedule.settled()
        _ = try schedule.clearFault()
    }
}

// --- [TESTS] ---------------------------------------------------------------------------

struct FrameScheduleTests {
    @Test func servesWaitersInOrderAndGivesACancelledWaitersSlotToTheNext() async throws {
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
        #expect(frames.results == [first: nil, second: nil])
        #expect(frames.schedule.completedThrough == second)
    }

    @Test func failsWorkSentBehindAFailureAndTakesNoMoreUntilItIsCleared() async throws {
        let frames = Frames()
        let (before, failed, after) = (try frames.send(), try frames.send(), try frames.send())
        frames.finish(failed, 3)
        #expect(throws: RenderingError.ringFaulted(failed)) { try frames.schedule.tryAcquire() }
        #expect(throws: RenderingError.ringFaulted(failed)) { try frames.schedule.clearFault() }
        frames.finish(before)
        frames.finish(after)
        #expect(frames.results == [before: nil, failed: .submissionFailed(failed, frames.error(3)), after: .ringFaulted(failed)])
        try await frames.recover()
        #expect(try frames.schedule.tryAcquire() != nil)
    }

    @Test func isClosedBeforeAnybodyHearsOfTheFailure() async throws {
        let schedule = FrameSchedule(depth: 2, access: GPUAccess(clock: HeldClock()))
        let answers = Mutex<[Result<Int?, RenderingError>]>([])
        let slots = try (0..<2).map { _ in try #require(try schedule.tryAcquire()) }
        let ids = try slots.map { slot in try schedule.begin(on: slot) { _, _ in answers.withLock { $0.append(Result { () throws(RenderingError) in try schedule.tryAcquire() }) } } }
        let executor = ManualExecutor()
        let waiter = Task(executorPreference: executor) { try await schedule.acquire() }
        executor.runUntilIdle()
        ids.forEach { id in schedule.complete(id, with: .init(start: 1, end: 2, error: Frames().error(3))) }
        executor.runUntilIdle()
        #expect(answers.withLock { $0 } == [.failure(.ringFaulted(ids[0])), .failure(.ringFaulted(ids[0]))])
        await #expect(throws: RenderingError.ringFaulted(ids[0])) { try await waiter.value }
    }

    @Test func neverRecoversOnceTheSystemRefusesTheProcess() async throws {
        let frames = Frames()
        let failed = try frames.send()
        let refusal = RenderingError.submissionFailed(failed, frames.error(4))
        frames.finish(failed, 4)
        frames.clock.advance(by: .seconds(86_400))
        await #expect(throws: refusal) { try await frames.recover() }
        #expect(throws: refusal) { try frames.schedule.tryAcquire() }
    }

    @Test func asksForAnotherQueueAfterAFailureOfUnknownReason() async throws {
        let frames = Frames()
        let failed = try frames.send()
        frames.finish(failed, 1_000)
        #expect(frames.schedule.fault?.reason == .internal)
        await #expect(throws: RenderingError.submissionFailed(failed, frames.error(1_000))) { try await frames.recover() }
        #expect(throws: RenderingError.ringFaulted(failed)) { try frames.schedule.tryAcquire() }
    }

    @Test func closesEveryRingOnceTheProcessIsRefusedOnOne() throws {
        let access = GPUAccess()
        let (refused, other) = (FrameSchedule(depth: 1, access: access), FrameSchedule(depth: 1, access: access))
        let slot = try #require(try refused.tryAcquire())
        let id = try refused.begin(on: slot) { _, _ in }
        let error = Frames().error(4)
        refused.complete(id, with: .init(start: 0, end: 0, error: error))
        #expect(throws: RenderingError.submissionFailed(id, error)) { try other.tryAcquire() }
    }

    @Test(arguments: [2, 3, 11, 14]) func restsAfterASecondOffenseUntilTheFirstIsAMinuteOld(_ driver: Int) async throws {
        let frames = Frames()
        frames.finish(try frames.send(), driver)
        try await frames.recover()
        frames.clock.advance(by: .seconds(20))
        frames.finish(try frames.send(), driver)
        await #expect(throws: RenderingError.suspended(for: .seconds(40))) { try await frames.recover() }
        #expect(throws: RenderingError.suspended(for: .seconds(40))) { try frames.schedule.tryAcquire() }
        frames.clock.advance(by: .seconds(40))
        try await frames.recover()
        #expect(try frames.schedule.tryAcquire() != nil)
    }

    @Test func countsFramesLostToOneHangAsOneOffense() async throws {
        let frames = Frames()
        try (0..<3).map { _ in try frames.send() }.forEach { frames.finish($0, 3) }
        try await frames.recover()
        #expect(try frames.schedule.tryAcquire() != nil)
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
