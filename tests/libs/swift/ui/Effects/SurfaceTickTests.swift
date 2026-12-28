internal import CustomDump
internal import Foundation
internal import Testing

@testable internal import Effects

// --- [TESTS] ---------------------------------------------------------------------------

struct SurfaceTickTests {
    @Test(arguments: [(0.016, false), (0.032, false), (0.0332, true), (0.034, true)]) func aSurfaceWaitsForItsIntervalButForgivesJitter(elapsed: TimeInterval, admits: Bool) {
        let configuration = MetalSurfaceConfiguration(minimumPresentationInterval: 1.0 / 30)
        let (clock, _) = SurfaceRenderClock().advancing(presentation: 1, deadline: nil, context: .idle, configuration: configuration, budget: .full)
        expectNoDifference(clock.admits(presentation: 1 + elapsed, configuration: configuration), admits)
    }

    @Test(arguments: [(0.05, 0.05), (0.1, 0.1), (0.6, 0.1)]) func aHitchMovesTimeByTheLongestStepAlone(gap: TimeInterval, step: TimeInterval) throws {
        let configuration = MetalSurfaceConfiguration(maximumFrameDelta: 0.1)
        let (clock, _) = SurfaceRenderClock().advancing(presentation: 1, deadline: nil, context: .idle, configuration: configuration, budget: .full)
        let (_, context) = clock.advancing(presentation: 1 + gap, deadline: nil, context: .idle, configuration: configuration, budget: .full)
        #expect(abs(context.time - step) < 1e-9)
        let timing = try #require(context.frameTiming)
        #expect(abs(timing.elapsed - step) < 1e-9)
    }

    @Test func timeStandsStillWhileASurfaceIsPaused() {
        let configuration = MetalSurfaceConfiguration(maximumFrameDelta: nil)
        func advanced(_ clock: SurfaceRenderClock, to presentation: TimeInterval) -> (clock: SurfaceRenderClock, context: EffectContext) {
            clock.advancing(presentation: presentation, deadline: nil, context: .idle, configuration: configuration, budget: .full)
        }
        let shown = advanced(advanced(SurfaceRenderClock(), to: 1).clock, to: 1.25)
        let resumed = advanced(shown.clock.paused, to: 5)
        expectNoDifference([shown.context.time, resumed.context.time, advanced(resumed.clock, to: 5.5).context.time], [0.25, 0.25, 0.75])
    }
}
