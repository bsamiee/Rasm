internal import CustomDump
internal import TestSupport
internal import Testing

@testable internal import Hosting

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.timeLimit(.minutes(1))) struct MainThreadWatchdogTests {
    @Test func reportsOneBlockedSampleThenTheLatencyOfTheAnswer() async throws {
        let (ticks, tick) = AsyncStream<Void>.makeStream()
        let (answers, answer) = AsyncStream<@Sendable () -> Void>.makeStream()
        defer {
            tick.finish()
            answer.finish()
        }
        let clock = ScheduledClock { _ in
            switch await ticks.first(where: { _ in true }) {
            case .some: break
            case nil: throw CancellationError()
            }
        }
        let frames = [StackFrame(image: "Editor", offset: 4, symbol: "main")]
        let watchdog = MainThreadWatchdog(.init(interval: .milliseconds(4), threshold: .milliseconds(8)), ping: { answer.yield($0) }, sampler: { _ in frames })
        var samples = watchdog.stalls(clock: clock).makeAsyncIterator()
        let reply = try #require(await answers.first { _ in true })
        tick.yield()
        tick.yield()
        let blocked = await samples.next()
        expectNoDifference(blocked, MainThreadStall(phase: .blocked(frames), latency: .milliseconds(8)))
        clock.advance(by: .milliseconds(1))
        reply()
        tick.yield()
        let recovered = await samples.next()
        expectNoDifference(recovered, MainThreadStall(phase: .answered, latency: .milliseconds(9)))
    }
}
