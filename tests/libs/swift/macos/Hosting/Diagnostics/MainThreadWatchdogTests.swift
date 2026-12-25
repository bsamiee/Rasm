internal import CoreFoundation
internal import CustomDump
internal import Processes
internal import Synchronization
internal import TestSupport
internal import Testing

@testable internal import Hosting

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.timeLimit(.minutes(1))) struct MainThreadWatchdogTests {
    private let executor = ManualExecutor()

    @Test func reportsOneStackOfALatePassAndThenItsWholeLength() async {
        let (clock, frames) = (HeldClock(), [StackFrame(image: "Editor", imageOffset: 4)])
        let samples = Atomic(0)
        let work = MainThreadWork(clock: clock)
        var stalls = work.stalls(over: .milliseconds(500), on: executor) {
            samples.add(1, ordering: .relaxed)
            return frames
        }.makeAsyncIterator()
        executor.runUntilIdle()
        clock.advance(by: .milliseconds(30))
        work.enter(.beforeWaiting)
        executor.runUntilIdle()
        let reported = [await stalls.next(), await stalls.next()]
        expectNoDifference(reported, [.init(phase: .blocked(frames), duration: .milliseconds(500)), .init(phase: .ended, duration: .milliseconds(530))])
        expectNoDifference(samples.load(ordering: .relaxed), 1)
    }

    @Test func sleepsOncePerPassAndNeverWhileTheMainThreadRests() {
        let sleeps = Atomic(0)
        let samples = Atomic(0)
        let clock = HeldClock { _ in try #require(sleeps.add(1, ordering: .relaxed).newValue < 9, "The watchdog polls") }
        let work = MainThreadWork(clock: clock)
        let stalls = work.stalls(over: .milliseconds(500), on: executor) {
            samples.add(1, ordering: .relaxed)
            return []
        }
        let slept = [[], [.beforeWaiting], [], [.afterWaiting, .beforeWaiting], []].map { (activities: [CFRunLoopActivity]) in
            clock.advance(by: .seconds(10))
            activities.forEach(work.enter)
            executor.runUntilIdle()
            return sleeps.load(ordering: .relaxed)
        }
        expectNoDifference(slept, [1, 1, 1, 2, 2])
        expectNoDifference(samples.load(ordering: .relaxed), 1)
        withExtendedLifetime(stalls) {}
    }

    @Test func aLoopThatGoesRoundWithoutRestIsNoStall() async throws {
        let (pauses, pause) = Call<Duration, Void>.held()
        let clock = HeldClock(pause: pause)
        let samples = Atomic(0)
        let work = MainThreadWork(clock: clock)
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
}
