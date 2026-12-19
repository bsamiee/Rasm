internal import CustomDump
internal import TestSupport
internal import Testing

@testable internal import Hosting

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.timeLimit(.minutes(1))) struct MainThreadWatchdogTests {
    @Test func reportsOneBlockedSampleThenTheLatencyOfTheAnswer() async throws {
        let (ticks, tick) = AsyncStream<Void>.makeStream()
        let (answers, answer) = AsyncStream<@Sendable () -> Void>.makeStream()
        let (waits, waiting) = AsyncStream<Duration>.makeStream()
        defer {
            tick.finish()
            answer.finish()
            waiting.finish()
        }
        let clock = ScheduledClock { delay in
            waiting.yield(delay)
            switch await ticks.first(where: { _ in true }) {
            case .some: break
            case nil: throw CancellationError()
            }
        }
        let frames = [StackFrame(image: "Editor", offset: 4, symbol: "main")]
        let interval = Duration.milliseconds(4)
        let threshold = interval * 2
        let watchdog = MainThreadWatchdog(.init(interval: interval, threshold: threshold), ping: { answer.yield($0) }, sampler: { _ in frames })
        var samples = watchdog.stalls(clock: clock).makeAsyncIterator()
        var scheduled = waits.makeAsyncIterator()
        let reply = try #require(await answers.first { _ in true })
        let firstWait = await scheduled.next(isolation: #isolation)
        expectNoDifference(firstWait, interval)
        tick.yield()
        let secondWait = await scheduled.next(isolation: #isolation)
        expectNoDifference(secondWait, interval)
        tick.yield()
        let blocked = await samples.next()
        expectNoDifference(blocked, MainThreadStall(phase: .blocked(frames), latency: threshold))
        let thirdWait = await scheduled.next(isolation: #isolation)
        expectNoDifference(thirdWait, interval)
        tick.yield()
        let fourthWait = await scheduled.next(isolation: #isolation)
        expectNoDifference(fourthWait, interval)
        let replyOffset = Duration.milliseconds(1)
        clock.advance(by: replyOffset)
        reply()
        clock.advance(by: interval)
        tick.yield()
        let recovered = await samples.next()
        expectNoDifference(recovered, MainThreadStall(phase: .answered, latency: threshold + interval + replyOffset))
        let recoveryWait = await scheduled.next(isolation: #isolation)
        expectNoDifference(recoveryWait, interval - replyOffset)
        tick.finish()
        let exhausted = await samples.next()
        expectNoDifference(exhausted, nil)
    }
}
