internal import CoreFoundation
internal import CustomDump
internal import Processes
internal import Synchronization
internal import TestSupport
internal import Testing

@testable internal import Hosting

// --- [FIXTURES] ------------------------------------------------------------------------

private let refused: [(thread: thread_act_t, end: UInt?, size: Int, limit: Int)] = [
    (0, 0x2000, 0x1000, 8), (.max, 0x2000, 0x1000, 8), (7, nil, 0x1000, 8), (7, 0x2000, 0, 8), (7, 0x100, 0x200, 8), (7, 0x2000, 0x1000, 0)
]

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.timeLimit(.minutes(1))) struct MainThreadWatchdogTests: ~Copyable {
    private let executor = ManualExecutor()

    deinit { executor.release() }

    // --- [STALLS]

    @Test func reportsOneStackOfALatePassItsWholeLengthAndTheNextPassOnItsOwn() async {
        let (clock, frames) = (HeldClock(), [StackFrame(image: "Editor", imageOffset: 4)])
        let work = MainThreadWork(clock: clock)
        let samples = Atomic(0)
        var stalls = work.stalls(over: .milliseconds(500), on: executor) {
            let passes: [CFRunLoopActivity] = samples.add(1, ordering: .relaxed).newValue == 1 ? [.beforeWaiting, .afterWaiting] : []
            clock.advance(by: passes.isEmpty ? .zero : .milliseconds(30))
            passes.forEach(work.enter)
            return frames
        }.makeAsyncIterator()
        executor.runUntilIdle()
        let reported = [await stalls.next(), await stalls.next(), await stalls.next()]
        expectNoDifference(
            reported, [.init(phase: .blocked(frames), duration: .milliseconds(500)), .init(phase: .ended, duration: .milliseconds(530)), .init(phase: .blocked(frames), duration: .milliseconds(500))])
    }

    @Test func sleepsOncePerPassAndNeverWhileTheMainThreadRests() {
        let sleeps = Atomic(0)
        let samples = Atomic(0)
        let clock = HeldClock { _ in sleeps.add(1, ordering: .relaxed) }
        let work = MainThreadWork(clock: clock)
        let stalls = work.stalls(over: .milliseconds(500), on: executor) {
            samples.add(1, ordering: .relaxed)
            return []
        }
        let passes: [[CFRunLoopActivity]] = [[], [.beforeWaiting], [], [.afterWaiting, .beforeWaiting], [], [.afterWaiting]]
        let counted = passes.map { activities in
            activities.forEach(work.enter)
            executor.runUntilIdle()
            clock.advance(by: .seconds(10))
            return [sleeps.load(ordering: .relaxed), samples.load(ordering: .relaxed)]
        }
        expectNoDifference(counted, [[1, 1], [1, 1], [1, 1], [1, 1], [1, 1], [2, 2]])
        withExtendedLifetime(stalls) {}
    }

    @Test func aLoopThatGoesRoundWithoutRestIsNoStall() async throws {
        let (pauses, pause) = Call<Duration, Void>.held()
        let clock = HeldClock(pause: pause)
        let work = MainThreadWork(clock: clock)
        let samples = Atomic(0)
        let stalls = work.stalls(over: .milliseconds(500), on: executor) {
            samples.add(1, ordering: .relaxed)
            return []
        }
        executor.runUntilIdle()
        let sleep = try #require(await pauses.first { _ in true })
        (0..<3).forEach { _ in
            clock.advance(by: .milliseconds(200))
            work.enter(.beforeTimers)
        }
        sleep.answer()
        executor.runUntilIdle()
        expectNoDifference(samples.load(ordering: .relaxed), 0)
        withExtendedLifetime(stalls) {}
    }

    // --- [STACKS]

    @Test(arguments: refused) func readsNoStackItCannotBound(thread: thread_act_t, end: UInt?, size: Int, limit: Int) {
        let frames = MainThreadWatchdog(.init(maximumFrames: limit), thread: thread, stackEnd: end, stackSize: size).backtrace(
            collect: { _, _, _, _ in
                Issue.record("The thread was suspended")
                return 0
            }, symbolicate: { address in StackFrame(image: "App", imageOffset: UInt64(address)) })
        expectNoDifference(frames, [])
    }

    @Test func namesOnlyTheAddressesItCollected() {
        var asked: [UInt] = []
        let frames = MainThreadWatchdog(.init(maximumFrames: 4), thread: 9, stackEnd: 0x2000, stackSize: 0x1000).backtrace(
            collect: { thread, low, high, buffer in
                asked = [UInt(thread), low, high]
                buffer?[0] = 0x1110
                buffer?[1] = 0x1220
                return 2
            }, symbolicate: { address in StackFrame(image: "App", imageOffset: UInt64(address)) })
        expectNoDifference(asked, [9, 0x1000, 0x2000])
        expectNoDifference(frames.map(\.imageOffset), [0x1110, 0x1220])
    }
}
