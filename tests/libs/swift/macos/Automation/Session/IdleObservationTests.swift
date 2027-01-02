internal import AsyncAlgorithms
internal import Concurrency
internal import CustomDump
internal import TestSupport
internal import Testing

@testable internal import Automation

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.timeLimit(.minutes(1))) struct IdleObservationTests {
    @Test(arguments: [(4.0, [Duration.milliseconds(400), .seconds(8)]), (0.5, [.milliseconds(50), .seconds(1)]), (0, [])]) func idlesForAMultipleOfTheTimeEachReadTook(
        ratio: Double, expected: [Duration]
    ) async {
        let waits = Recorded<Duration>()
        let clock = HeldClock { wait in waits.append(wait) }
        await [Duration.milliseconds(100), .seconds(2)].async.forEach(idlingFor: ratio, clock: clock, until: { AsyncStream { _ in } }, perform: { cost in clock.advance(by: cost) })
        expectNoDifference(waits.elements, expected)
    }

    @Test func spendsABoundedShareOnAnApplicationThatNeverStopsChanging() async {
        let clock = HeldClock()
        let began = clock.now
        let (changes, change) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        change.yield()
        await changes.prefix(50).forEach(
            idlingFor: 4, clock: clock, until: { AsyncStream { _ in } },
            perform: { _ in
                clock.advance(by: .milliseconds(200))
                change.yield()
            })
        expectNoDifference(began.duration(to: clock.now), .seconds(50))
    }

    @Test func endsItsIdleTimeAtACallersDemand() async {
        let (demands, demand) = AsyncStream<Void>.makeStream()
        let clock = HeldClock { _ in
            demand.yield()
            try await Task.waitForCancellation()
        }
        let began = clock.now
        await [1, 2].async.forEach(idlingFor: 4, clock: clock, until: { demands }, perform: { _ in clock.advance(by: .milliseconds(10)) })
        expectNoDifference(began.duration(to: clock.now), .milliseconds(20))
    }
}
