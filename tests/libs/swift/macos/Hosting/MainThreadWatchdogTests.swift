internal import CustomDump
internal import TestSupport
internal import Testing

@testable internal import Hosting

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.timeLimit(.minutes(1))) struct MainThreadWatchdogTests {
    @Test func reportsOneBlockedSampleThenTheLatencyOfTheAnswer() async throws {
        let (pauses, pause) = Call<Duration, Void>.held()
        let (answers, answer) = AsyncStream<@Sendable () -> Void>.makeStream()
        defer { answer.finish() }
        let clock = HeldClock(pause: pause)
        let frames = [StackFrame(image: "Editor", imageOffset: 4, symbol: "main")]
        let interval = Duration.milliseconds(4)
        let threshold = interval * 2
        let watchdog = MainThreadWatchdog(.init(interval: interval, threshold: threshold), ping: { answer.yield($0) }, sampler: { _ in frames })
        var samples = watchdog.stalls(clock: clock).makeAsyncIterator()
        var scheduled = pauses.makeAsyncIterator()
        let reply = try #require(await answers.first { _ in true })
        let first = try #require(await scheduled.next())
        first.answer()
        let second = try #require(await scheduled.next())
        second.answer()
        let blocked = await samples.next()
        expectNoDifference(blocked, MainThreadStall(phase: .blocked(frames), latency: threshold))
        let third = try #require(await scheduled.next())
        third.answer()
        let fourth = try #require(await scheduled.next())
        let replyOffset = Duration.milliseconds(1)
        clock.advance(by: replyOffset)
        reply()
        clock.advance(by: interval)
        fourth.answer()
        let recovered = await samples.next()
        expectNoDifference(recovered, MainThreadStall(phase: .answered, latency: threshold + interval + replyOffset))
        let last = try #require(await scheduled.next())
        expectNoDifference([first, second, third, fourth, last].map(\.input), [interval, interval, interval, interval, interval - replyOffset])
        last.refuse(CancellationError())
        let exhausted = await samples.next()
        expectNoDifference(exhausted, nil)
    }
}
