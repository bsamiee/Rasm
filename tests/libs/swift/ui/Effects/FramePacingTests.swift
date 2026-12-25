internal import CustomDump
internal import Foundation
internal import Testing

@testable internal import Effects

// --- [TESTS] ---------------------------------------------------------------------------

struct FramePacingTests {
    private static let refresh = 1.0 / 120

    private static func drawn(for duration: TimeInterval, over seconds: Int, by pacing: inout FramePacing) -> [TimeInterval] {
        (0..<(seconds * 120)).reduce(into: []) { drawn, tick in
            let now = Double(tick) * refresh
            switch pacing.admits(now, after: drawn.last) {
            case true:
                pacing.record(duration, at: now)
                drawn.append(now)
            case false: ()
            }
        }
    }

    @Test(arguments: [(0.004, 120), (0.012, 60), (0.018, 40), (0.024, 30)]) func slowWorkRunsAtTheNextRateItCanHold(_ duration: TimeInterval, _ rate: Int) {
        var pacing = FramePacing(interval: Self.refresh)
        let settled = Self.drawn(for: duration, over: 3, by: &pacing).filter { frame in frame >= 1 && frame < 2 }
        expectNoDifference(settled.count, rate)
    }

    @Test func aRateReturnsStepByStepOnceItsWorkIsLight() {
        var pacing = FramePacing(limits: .init(spareFrames: 10), interval: Self.refresh)
        let divisors = ([TimeInterval](repeating: 0.018, count: 3) + [TimeInterval](repeating: 0.001, count: 20)).map { duration in
            pacing.record(duration, at: 0)
            return pacing.divisor
        }
        expectNoDifference(divisors, [1, 1] + [Int](repeating: 3, count: 10) + [Int](repeating: 2, count: 10) + [1])
    }

    @Test func slowFramesDoNotQueueUpBeforeOtherWork() {
        var pacing = FramePacing(interval: Self.refresh)
        let queued = [0.001, 0.018, 0.018, 0.018, 0.018, 0.001].map { duration in
            pacing.record(duration, at: 0)
            return pacing.framesInFlight(of: 3)
        }
        expectNoDifference(queued, [3, 2, 1, 1, 1, 1])
    }

    @Test func workThatFitsNoRateIsTriedAFewTimesAnHour() {
        var pacing = FramePacing(interval: Self.refresh)
        let attempts = Self.drawn(for: 0.5, over: 3600, by: &pacing)
        #expect((3...100).contains(attempts.count))
        let last = attempts.last ?? 0
        #expect(!pacing.admits(last + 30, after: last))
    }

    @Test func framesFailingTogetherCountAsOneFailure() {
        var pacing = FramePacing(interval: Self.refresh)
        let resumed = [0.0, 0.01, 0.02, 1, 1.01, 3, 7].map { now in
            pacing.rest(at: now)
            return pacing.resumes
        }
        expectNoDifference(resumed, [1, 1, 1, 3, 3, 7, 15])
    }

    @Test(arguments: [TimeInterval.nan, .infinity, -.infinity, -1, 0, .greatestFiniteMagnitude]) func aDurationTheClockCannotMeanIsReadWithoutATrap(_ duration: TimeInterval) {
        var pacing = FramePacing(interval: Self.refresh)
        (0..<4).forEach { tick in pacing.record(duration, at: Double(tick) * Self.refresh) }
        #expect((1...12).contains(pacing.divisor))
    }
}
