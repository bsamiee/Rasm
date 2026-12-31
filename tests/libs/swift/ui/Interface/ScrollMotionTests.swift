internal import CoreGraphics
internal import CustomDump
internal import Foundation
internal import PropertyBased
internal import QuartzCore
internal import SwiftUI
internal import Testing

@testable internal import Interface

// --- [TESTS] ---------------------------------------------------------------------------

struct ScrollMotionTests {

    // --- [MOMENTUM]

    @Test func momentumCoversTheDistanceItsVelocityStates() async {
        await propertyCheck(
            input: Gen.double(in: 1...6_000), Gen.bool, Gen.double(in: 0.001...0.999),
            perform: { speed, isBackward, share in
                let momentum = QuarticMomentum(initialVelocity: isBackward ? -speed : speed)
                let (time, step) = (momentum.duration * share, momentum.duration * 1e-4)
                let slope = (momentum.sample(at: time + step).offset - momentum.sample(at: time - step).offset) / (2 * step)
                #expect(abs(slope - momentum.sample(at: time).velocity) < 1e-6 * speed)
            }, sourceLocation: #Testing::sourceLocation)
    }

    @Test func momentumStartsAtItsVelocityAndRestsWhereItSaidItWould() {
        let momentum = QuarticMomentum(initialVelocity: -800)
        let (start, rest) = (QuarticMomentum.Sample(offset: 0, velocity: -800, isFinished: false), QuarticMomentum.Sample(offset: momentum.totalOffset, velocity: 0, isFinished: true))
        expectNoDifference([-1, 0, momentum.duration, 60].map(momentum.sample), [start, start, rest, rest])
    }

    @Test(arguments: [(0, 0), (1_000, 2), (-1_000, 2), (1_500, 3), (9_000, 3)] as [(Double, TimeInterval)]) func aFasterThrowLastsLongerUpToItsLimit(velocity: Double, duration: TimeInterval) {
        expectNoDifference(QuarticMomentum(initialVelocity: velocity, deceleration: 500, maxDuration: 3).duration, duration)
    }

    @Test(arguments: [(48, 0), (-300, 900), (0, -2_000)] as [(Double, Double)]) func whatAScrollHasLeftComesToRestWithoutAJump(delta: Double, velocity: Double) {
        let curve = ResidualScrollCurve(delta: delta, spring: .snappy, restEpsilon: 0.1, initialVelocity: velocity)
        expectNoDifference(curve.residual(at: 0), delta)
        #expect(abs(curve.residual(at: curve.restDuration.nextDown)) < 1)
        expectNoDifference(curve.residual(at: curve.restDuration), 0)
    }

    // --- [STEPS]

    @Test(arguments: [0, -1, CGFloat.nan, .infinity]) func pixelStepsRefuseASizeThatCountsNothing(size: CGFloat) { expectNoDifference(PixelStepAccumulator(stepSize: size), nil) }

    @Test func pixelStepsAndRemainderAddUpToTheDistanceSinceTheLastTurn() async {
        await propertyCheck(
            input: Gen.double(in: -40...40).array(of: 1...30), Gen.double(in: 1...25),
            perform: { deltas, size in
                var accumulator = PixelStepAccumulator(stepSize: CGFloat(size))
                _ = deltas.reduce((distance: CGFloat.zero, counted: CGFloat.zero)) { run, delta in
                    let turned = delta * Double(run.distance - run.counted) < 0
                    let steps = accumulator?.accumulate(CGFloat(delta)) ?? 0
                    let start = turned ? (distance: 0, counted: 0) : run
                    let next = (distance: start.distance + CGFloat(delta), counted: start.counted + CGFloat(steps) * CGFloat(size))
                    #expect(abs(next.distance - next.counted - (accumulator?.remainder ?? .nan)) < 1e-6)
                    return next
                }
            }, sourceLocation: #Testing::sourceLocation)
    }

    // --- [PACING]

    @Test func aFrameLastsSinceTheOneBeforeItAndIsCountedOnce() {
        var state = FramePacerState()
        let ticks = [(16, 16.25), (-Double.infinity, 16.75), (16.75, 17), (16.75, 16.875)].map { shown, target in state.recordFrame(timestamp: shown, targetTimestamp: target) }
        expectNoDifference(ticks.map { $0?.duration }, [0.25, nil, 0.75, nil])
        expectNoDifference(ticks.map { $0?.elapsed }, [0.25, nil, 1, nil])
    }

    @Test(arguments: [(RenderActivity.paused, false), (.active, true)]) func timeStandsStillWhileFramesRest(activity: RenderActivity, isPaused: Bool) {
        var state = FramePacerState()
        let shown = state.recordFrame(timestamp: 16, targetTimestamp: 16.25)
        (state.activity, state.isPaused) = (activity, isPaused)
        let held = state.recordFrame(timestamp: 20, targetTimestamp: 20.25)
        (state.activity, state.isPaused) = (.active, false)
        let resumed = state.recordFrame(timestamp: 32, targetTimestamp: 32.25)
        expectNoDifference([shown, held, resumed].map { $0?.elapsed }, [0.25, nil, 0.5])
    }

    @Test(arguments: [(.active, nil, 64), (.active, 96, 96), (.throttled(hz: 47), 96, 47)] as [(RenderActivity, Float?, Int)]) func aFrameRunsAtTheRateAskedForOrElseAtItsOwn(
        activity: RenderActivity, preferred: Float?, hz: Int
    ) {
        var state = FramePacerState(activity: activity, preferredFrameRateRange: preferred.map { CAFrameRateRange(minimum: 80, maximum: 120, preferred: $0) })
        expectNoDifference(state.recordFrame(timestamp: 16, targetTimestamp: 16.015625)?.targetHz, hz)
    }

    @Test func resetFramesCountFromZero() {
        var state = FramePacerState()
        _ = state.recordFrame(timestamp: 16, targetTimestamp: 16.25)
        state.reset()
        expectNoDifference(state.recordFrame(timestamp: 40, targetTimestamp: 40.25)?.elapsed, 0.25)
    }
}
