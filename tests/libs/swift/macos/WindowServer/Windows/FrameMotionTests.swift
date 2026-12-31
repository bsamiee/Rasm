internal import AsyncAlgorithms
internal import CustomDump
internal import SwiftUI
internal import TestSupport
internal import Testing

@testable internal import WindowServer

// --- [TESTS] ---------------------------------------------------------------------------

struct FrameMotionTests {
    @Test(arguments: [
        (FrameMotion.instant, [Double]()), (.eased(.easeOut, over: .milliseconds(40), every: .milliseconds(16)), [0.571, 0.938]), (.eased(over: .nanoseconds(5), every: .zero), []),
        (.eased(over: .zero), [])
    ]) func motionStepsAlongThePublishedCurve(motion: FrameMotion, expected: [Double]) async {
        let steps = await Array(motion.steps(clock: HeldClock()))
        expectNoDifference(steps.map { step in (step * 1_000).rounded() / 1_000 }, expected)
    }

    @Test(arguments: [(Duration.zero, 0.0), (.milliseconds(45), 0.25), (.milliseconds(180), 1), (.seconds(9), 1), (.milliseconds(-5), 0)]) func aMotionIsAtOneOnceItsTimeHasPassed(
        elapsed: Duration, expected: Double
    ) {
        expectNoDifference(FrameMotion.eased(.linear).progress(after: elapsed), expected)
        expectNoDifference(FrameMotion.instant.progress(after: elapsed), 1)
    }

    @Test(.timeLimit(.minutes(1))) func aMotionPacedByTheDisplayEndsWithItsTimeWhateverTheDisplayDoes() async {
        let clock = HeldClock()
        let started = clock.now
        let steps = await Array(FrameMotion.eased(.linear, over: .milliseconds(40)).steps(clock: clock))
        expectNoDifference(started.duration(to: clock.now), .milliseconds(40))
        #expect(steps.allSatisfy { step in (0..<1).contains(step) })
    }
}
