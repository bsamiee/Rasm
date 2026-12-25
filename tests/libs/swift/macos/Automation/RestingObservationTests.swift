internal import AsyncAlgorithms
internal import Concurrency
internal import CustomDump
internal import Synchronization
internal import TestSupport
internal import Testing

@testable internal import Automation

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.timeLimit(.minutes(1))) struct RestingObservationTests {
    @Test(arguments: [(4.0, [Duration.milliseconds(400), .seconds(8)]), (0.5, [.milliseconds(50), .seconds(1)]), (0, [])]) func restsForAMultipleOfTheTimeEachReadTook(
        multiple: Double, expected: [Duration]
    ) async {
        let rests = Mutex<[Duration]>([])
        let clock = HeldClock { rest in rests.withLock { held in held.append(rest) } }
        await [Duration.milliseconds(100), .seconds(2)].async.forEach(resting: multiple, clock: clock, until: { AsyncStream { _ in } }, perform: { cost in clock.advance(by: cost) })
        expectNoDifference(rests.withLock(\.self), expected)
    }

    @Test func spendsABoundedShareOnAnApplicationThatNeverStopsChanging() async {
        let (changes, change) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let clock = HeldClock { _ in change.yield() }
        let started = clock.now
        let reading = Mutex(Duration.zero)
        change.yield()
        await changes.prefix(50).forEach(
            resting: 4, clock: clock, until: { AsyncStream { _ in } },
            perform: { _ in
                clock.advance(by: .milliseconds(200))
                reading.withLock { spent in spent += .milliseconds(200) }
                change.yield()
            })
        expectNoDifference(reading.withLock(\.self) / started.duration(to: clock.now), 0.2)
    }

    @Test func endsItsRestAtACallersDemand() async {
        let (demands, demand) = AsyncStream<Void>.makeStream()
        let clock = HeldClock { _ in
            demand.yield()
            _ = await Task.withDeadline(in: .seconds(2)) { await AsyncStream<Void> { _ in }.first { _ in true } }
        }
        let started = clock.now
        await [1, 2].async.forEach(resting: 4, clock: clock, until: { demands }, perform: { _ in clock.advance(by: .milliseconds(10)) })
        expectNoDifference(started.duration(to: clock.now), .milliseconds(20))
    }
}
