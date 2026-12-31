internal import Concurrency
internal import CustomDump
internal import Dispatch
internal import Foundation
internal import Synchronization
internal import Tagged
internal import TestSupport
internal import Testing

@testable internal import Rendering

// --- [FIXTURES] ------------------------------------------------------------------------

private final class HeldWork: Sendable {
    let queue = DispatchQueue(label: "FrameScheduleTests")
    private let started = AsyncStream<Void>.makeStream()
    private let ended = DispatchSemaphore(value: 0)

    func run() {
        started.continuation.yield()
        _ = ended.wait(timeout: .now() + .seconds(5))
    }

    func start() async { _ = await started.stream.first { _ in true } }

    func end() { ended.signal() }
}

private final class Capture: Sendable {
    private let released: Deferred<Void, Never>

    init(_ released: Deferred<Void, Never>) { self.released = released }

    deinit { released.resolve() }
}

// --- [TESTS] ---------------------------------------------------------------------------

struct FrameScheduleTests {

    // --- [SLOTS]

    @Test func servesWaitersInOrderAndGivesACancelledWaitersSlotToTheNext() async throws {
        let frames = Frames(depth: 1)
        let slot = try #require(try frames.schedule.tryAcquire())
        let executor = ManualExecutor()
        let served = Recorded<Int>()
        let waiters = (0..<3).map { index in
            Task(executorPreference: executor) {
                let slot = try await frames.schedule.acquire()
                served.append(index)
                frames.schedule.release(slot)
            }
        }
        executor.runUntilIdle()
        frames.schedule.release(slot)
        #expect(try frames.schedule.tryAcquire() == nil, "A slot granted to a waiter was taken from it")
        waiters[0].cancel()
        executor.runUntilIdle()
        #expect(served.elements == [1, 2])
        await #expect(throws: RenderingError.cancelled) { try await waiters[0].value }
        #expect(try frames.schedule.tryAcquire() == slot)
    }

    // --- [ANSWERS]

    @Test func reportsFramesInTheOrderTheyWereSent() throws {
        let frames = Frames()
        let (first, second) = (try frames.send(), try frames.send())
        frames.finish(second)
        #expect(frames.record.answers == [])
        #expect(frames.record.retired == [], "Memory of a frame returned while an earlier one can read it")
        #expect(frames.schedule.completedThrough == 0)
        frames.finish(first)
        #expect(frames.record.answers == [.init(first), .init(second)])
        #expect(frames.record.signaled == [first, second])
        #expect(frames.record.retired == [first, second])
        #expect(frames.schedule.completedThrough == second)
    }

    @Test func aFailureTakesTheFramesBehindItAndNoneBefore() throws {
        let frames = Frames()
        let (before, failed, after) = (try frames.send(), try frames.send(), try frames.send())
        frames.finish(failed, 3)
        frames.finish(before)
        frames.finish(after)
        #expect(frames.record.answers == [.init(before), .init(failed, .submissionFailed(failed, .gpu(3))), .init(after, .ringFaulted(failed))])
        #expect(frames.record.signaled == [before, failed, after], "Another queue waits for a frame that failed")
    }

    @Test func isClosedBeforeAnybodyHearsOfTheFailure() async throws {
        let schedule = FrameSchedule(depth: 2, limit: .seconds(3), access: GPUAccess(scheduler: Time().scheduler))
        let answers = Recorded<Result<Int?, RenderingError>>()
        let slots = try (0..<2).map { _ in try #require(try schedule.tryAcquire()) }
        let ids = try slots.map { slot in try schedule.begin(on: slot, answer: { _, _ in answers.append(Result { () throws(RenderingError) in try schedule.tryAcquire() }) }) }
        let executor = ManualExecutor()
        let waiter = Task(executorPreference: executor) { try await schedule.acquire() }
        executor.runUntilIdle()
        ids.forEach { id in schedule.complete(id, with: .init(start: 1, end: 2, error: .gpu(3))) }
        executor.runUntilIdle()
        #expect(answers.elements == [.failure(.ringFaulted(ids[0])), .failure(.ringFaulted(ids[0]))])
        await #expect(throws: RenderingError.ringFaulted(ids[0])) { try await waiter.value }
    }

    // --- [RETIREMENT]

    @Test(arguments: [[0, 1], [1, 0]], [nil, 4]) func retirementIsReportedOnceTheLastFrameGaveBackItsMemoryAndItsSlot(order: [Int], driver: Int?) async throws {
        let frames = Frames(depth: 2)
        let executor = ManualExecutor()
        defer { executor.release() }
        let released = Deferred<Void, Never>()
        let seen = Recorded<[Int]>()
        func join() -> Task<Void, any Error> {
            Task(executorPreference: executor) {
                try await frames.schedule.waitForRetirement()
                let free = released.isResolved ? frames.schedule.freeSlots.sorted() : []
                seen.append(free)
            }
        }
        let earlier = try frames.send()
        let first = join()
        executor.runUntilIdle()
        frames.finish(earlier)
        executor.runUntilIdle()
        try await first.value
        let head = try frames.send()
        let last = try frames.schedule.begin(
            on: #require(try frames.schedule.tryAcquire()), answer: { _, _ in },
            retire: { [capture = Capture(released)] in
                executor.runUntilIdle()
                #expect(frames.schedule.inFlightCount == 0)
                #expect(seen.elements.count == 1)
                extendLifetime(capture)
            })
        let (leaving, waiting) = (join(), join())
        executor.runUntilIdle()
        leaving.cancel()
        order.forEach { index in
            frames.finish([head, last][index], driver)
            executor.runUntilIdle()
        }
        await #expect(throws: RenderingError.cancelled) { try await leaving.value }
        try await waiting.value
        expectNoDifference(seen.elements, [[], [0, 1]])
    }

    @Test(arguments: [(3, 0), (4, 2)]) func aDrainWaitsForTheOtherFramesOnlyWhereTheirQueueCanRunAgain(driver: Int, inFlight: Int) async throws {
        let frames = Frames()
        let (head, failed) = (try frames.send(), try frames.send())
        let executor = ManualExecutor()
        defer { executor.release() }
        let draining = Task(executorPreference: executor) {
            try await frames.schedule.drained()
            return frames.schedule.inFlightCount
        }
        executor.runUntilIdle()
        frames.finish(failed, driver)
        executor.runUntilIdle()
        frames.finish(head)
        executor.runUntilIdle()
        let remaining = try await draining.value
        #expect(remaining == inFlight)
    }

    @Test func aFollowerThatEndsDuringCleanupRetiresAfterIt() throws {
        let schedule = Frames(depth: 2).schedule
        let slots = try (0..<2).map { _ in try #require(try schedule.tryAcquire()) }
        let follower = Mutex<GPUCommitMetrics.ID?>(nil)
        let turns = Recorded<String>()
        let head = try schedule.begin(
            on: slots[0], answer: { _, _ in },
            retire: {
                let ended = [follower.withLock(\.self)].compactMap(\.self)
                ended.forEach { id in schedule.complete(id, with: .unmeasured) }
                turns.append("head")
            })
        let next = try schedule.begin(on: slots[1], answer: { _, _ in }, retire: { turns.append("follower") })
        follower.withLock { $0 = next }
        schedule.complete(head, with: .unmeasured)
        #expect(turns.elements == ["head", "follower"])
        #expect(schedule.freeSlots == slots)
    }

    // --- [RECOVERY]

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

    @Test func closesEveryRingForGoodOnceTheSystemRefusesTheProcess() async throws {
        let refused = Frames()
        let other = Frames(sharing: refused)
        let failed = try refused.send()
        let refusal = RenderingError.submissionFailed(failed, .gpu(4))
        refused.finish(failed, 4)
        refused.time.advance(by: .seconds(86_400))
        await #expect(throws: refusal) { try await refused.recover() }
        #expect(throws: refusal) { try refused.schedule.tryAcquire() }
        #expect(throws: refusal) { try other.schedule.tryAcquire() }
        #expect(throws: refusal) { try other.begin(on: 0) }
        #expect(other.record.retired == [nil], "A refused frame keeps its memory")
    }

    @Test func asksForAnotherQueueAfterAFailureOfUnknownReason() async throws {
        let frames = Frames()
        let failed = try frames.send()
        frames.finish(failed, 1_000)
        #expect(frames.schedule.fault?.reason == .internal)
        await #expect(throws: RenderingError.submissionFailed(failed, .gpu(1_000))) { try await frames.recover() }
        #expect(throws: RenderingError.ringFaulted(failed)) { try frames.schedule.tryAcquire() }
    }

    @Test(arguments: [(3, .failure(.suspended(for: .seconds(40)))), (11, .failure(.suspended(for: .seconds(40)))), (5, .success(true)), (8, .success(true))] as [(Int, Result<Bool, RenderingError>)])
    func restsAfterASecondHangOrBadAccessUntilTheFirstIsAMinuteOld(_ driver: Int, _ expected: Result<Bool, RenderingError>) async throws {
        let frames = Frames()
        frames.finish(try frames.send(), driver)
        try await frames.recover()
        frames.time.advance(by: .seconds(20))
        frames.finish(try frames.send(), driver)
        let recovered = await Result { () async throws(RenderingError) in try await frames.recover() }.map { _ in true }
        let acquired = Result { () throws(RenderingError) in try frames.schedule.tryAcquire() != nil }
        #expect([recovered, acquired] == [expected, expected])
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

    @Test func aHangCountsOnceBehindAFailureThatIsNone() async throws {
        let frames = Frames()
        let (full, invalid) = (try frames.send(), try frames.send())
        frames.finish(full, 8)
        frames.finish(invalid, 11)
        try await frames.recover()
        frames.time.advance(by: .seconds(20))
        frames.finish(try frames.send(), 3)
        #expect(throws: RenderingError.suspended(for: .seconds(40))) { try Frames(sharing: frames).schedule.tryAcquire() }
    }

    @Test func anyTwoOfThreeHangsKeepEveryRingAtRest() throws {
        let first = Frames()
        let rings = [first, Frames(sharing: first), Frames(sharing: first)]
        let tickets = try rings.map { ring in try ring.send() }
        zip(rings, tickets).forEach { ring, ticket in
            ring.finish(ticket, 3)
            first.time.advance(by: .seconds(1))
        }
        let fresh = Frames(sharing: first)
        #expect(throws: RenderingError.suspended(for: .seconds(58))) { try fresh.schedule.tryAcquire() }
        first.time.advance(by: .seconds(57))
        #expect(throws: RenderingError.suspended(for: .seconds(1))) { try fresh.schedule.tryAcquire() }
        first.time.advance(by: .seconds(1))
        #expect(try fresh.schedule.tryAcquire() != nil)
    }

    @Test(arguments: [[0, 1], [1, 0]]) func aHangAndARefusalEndAlikeInEitherOrder(order: [Int]) throws {
        let frames = Frames()
        let tickets = [try frames.send(), try frames.send()]
        order.forEach { index in frames.finish(tickets[index], [3, 4][index]) }
        let refusal = RenderingError.submissionFailed(tickets[1], .gpu(4))
        expectNoDifference(frames.record.answers, [.init(tickets[0], .submissionFailed(tickets[0], .gpu(3))), .init(tickets[1], refusal)])
        #expect(throws: refusal) { try Frames(sharing: frames).schedule.tryAcquire() }
    }

    // --- [MEMORY]

    enum Ending: CaseIterable {
        case afterTheAttempt
        case duringTheAttempt
        case whileItsMemoryReturns
    }

    @Test(arguments: Ending.allCases) func triesAgainWheneverTheFrameHoldingItsMemoryEnds(_ ending: Ending) async throws {
        let schedule = FrameSchedule(depth: 2, limit: .seconds(3), access: GPUAccess(scheduler: Time().scheduler))
        let refusal = RenderingError.unmet(.workingSet(bytes: 2, limit: 1))
        let ended = FrameSchedule.Feedback(start: 1, end: 2, error: nil)
        let executor = ManualExecutor()
        let isFree = Mutex(false)
        let slot = try #require(try schedule.tryAcquire())
        let running = try schedule.begin(
            on: slot, answer: { _, _ in },
            retire: {
                switch ending {
                case .whileItsMemoryReturns: executor.runUntilIdle()
                case .afterTheAttempt, .duringTheAttempt: ()
                }
                isFree.withLock { $0 = true }
            })
        let waiting = Task(executorPreference: executor) {
            try await schedule.waitingForMemory(attempts: 3) { () async throws(RenderingError) in
                let hadRoom = isFree.withLock { $0 }
                switch (ending, hadRoom) {
                case (.duringTheAttempt, false): schedule.complete(running, with: ended)
                default: ()
                }
                try RenderingError.require(hadRoom, .workingSet(bytes: 2, limit: 1))
                return 7
            }
        }
        switch ending {
        case .afterTheAttempt:
            executor.runUntilIdle()
            schedule.complete(running, with: ended)
        case .duringTheAttempt: ()
        case .whileItsMemoryReturns: schedule.complete(running, with: ended)
        }
        executor.release()
        #expect(try await waiting.value == 7)
        await #expect(throws: refusal) { try await schedule.waitingForMemory(attempts: 3) { () async throws(RenderingError) -> Int in throw refusal } }
    }

    // --- [BLOCKING_WORK]

    @Test func takesTheNextPieceOfBlockingWorkWhicheverWayTheLastOneEnded() async throws {
        let schedule = Frames(depth: 1).schedule
        let queue = DispatchQueue(label: "FrameScheduleTests")
        await #expect(throws: RenderingError.metal4Unsupported) { try await schedule.run(on: queue) { () throws(RenderingError) in throw .metal4Unsupported } }
        await #expect(throws: RenderingError.unmet(.requiredInput)) { try await schedule.run { _ throws(RenderingError) in throw .unmet(.requiredInput) } }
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
        let held = HeldWork()
        let executor = ManualExecutor()
        let hasReturned = Mutex(false)
        let work = Task(executorPreference: executor) {
            try await schedule.run(on: held.queue) { held.run() }
            hasReturned.withLock { $0 = true }
        }
        executor.runUntilIdle()
        await held.start()
        work.cancel()
        executor.runUntilIdle()
        #expect(!hasReturned.withLock { $0 })
        #expect(schedule.inFlightCount == 1)
        held.end()
        executor.release()
        try await work.value
    }

    @Test func leavesBlockingWorkThatPassesItsLimit() async throws {
        let frames = Frames(depth: 1)
        let held = HeldWork()
        let work = Task { try await frames.schedule.run(on: held.queue) { held.run() } }
        await held.start()
        frames.time.advance(by: .seconds(3))
        #expect(throws: RenderingError.renderTimedOut(.seconds(3))) { try frames.schedule.tryAcquire() }
        held.end()
        await #expect(throws: RenderingError.renderTimedOut(.seconds(3))) { try await work.value }
        await withCheckedContinuation { drained in held.queue.async { drained.resume() } }
        try await frames.recover()
        #expect(try frames.schedule.tryAcquire() == 0)
    }
}
