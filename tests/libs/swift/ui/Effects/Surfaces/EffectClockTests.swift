internal import CustomDump
internal import Foundation
internal import Testing

@testable internal import Effects

// --- [TESTS] ---------------------------------------------------------------------------

struct EffectClockTests {
    @Test(arguments: [(0.016, false), (0.032, false), (0.0332, true), (0.034, true)]) func aSurfaceWaitsForItsIntervalButForgivesJitter(elapsed: TimeInterval, admits: Bool) {
        expectNoDifference(MetalSurfaceConfiguration(minimumPresentationInterval: 1.0 / 30).admits(1 + elapsed, after: 1), admits)
    }

    @Test func timeStandsStillWhileASurfaceIsPaused() {
        let shown = EffectClock().showing(at: 1, isRunning: true).clock.showing(at: 1.25, isRunning: true).clock
        let resumed = shown.resting().showing(at: 5, isRunning: true).clock
        let later = resumed.showing(at: 5.5, isRunning: true).clock
        expectNoDifference([shown.time(at: 1.25), resumed.time(at: 5), later.time(at: 5.5)], [0.25, 0.25, 0.75])
    }
}
