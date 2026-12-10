import Foundation
import Motion
import SwiftUI
import Testing

// --- [OPERATIONS] ----------------------------------------------------------------------

@Suite
struct ScrollMotionTests {
    @Test
    func rubberBandSatisfiesSymmetryBoundsAndRoundTrip() {
        let band = RubberBand.standard
        let defaultResistance = band.resistance == 0.075
        let zeroOffset = band.offset(for: 0, dimension: 400) == 0
        let zeroDimension = band.offset(for: 120, dimension: 0) == 0 && band.inverseOffset(for: 20, dimension: -10) == 0
        #expect(defaultResistance)
        #expect(zeroOffset)
        #expect(zeroDimension)

        let positive = band.offset(for: 120, dimension: 400)
        let negative = band.offset(for: -120, dimension: 400)
        let boundedPositive = positive > 0 && positive < 400
        let oddSymmetric = negative == -positive
        #expect(boundedPositive)
        #expect(oddSymmetric)

        let extremeBounded = band.offset(for: 1_000_000, dimension: 400) < 400
        let recoveredPositive = band.inverseOffset(for: positive, dimension: 400)
        let recoveredNegative = band.inverseOffset(for: negative, dimension: 400)
        let roundTripPositive = abs(recoveredPositive - 120) < 1e-9
        let roundTripNegative = abs(recoveredNegative + 120) < 1e-9
        let saturatedInverseIsFinite = band.inverseOffset(for: 400, dimension: 400).isFinite
        #expect(extremeBounded)
        #expect(roundTripPositive)
        #expect(roundTripNegative)
        #expect(saturatedInverseIsFinite)
    }

    @Test
    func quarticMomentumReachesExactStopWithinMaxDuration() {
        let moderate = QuarticMomentum(initialVelocity: 800)
        let durationCorrect = abs(moderate.duration - 0.8) < 1e-12
        let offsetCorrect = abs(moderate.totalOffset - 160.0) < 1e-12
        #expect(durationCorrect)
        #expect(offsetCorrect)

        let beforeStart = moderate.sample(at: -0.1)
        let start = moderate.sample(at: 0)
        let startsAtOrigin = start.offset == 0 && start.velocity == 800 && !start.isFinished
        let beforeStartMatchesOrigin = beforeStart == start
        #expect(startsAtOrigin)
        #expect(beforeStartMatchesOrigin)

        let mid = moderate.sample(at: 0.4)
        let midVelocityCorrect = abs(mid.velocity - 100.0) < 1e-9
        let midOffsetCorrect = abs(mid.offset - 150.0) < 1e-9
        #expect(midVelocityCorrect)
        #expect(midOffsetCorrect)

        let end = moderate.sample(at: 0.8)
        let finishedExact = end.isFinished && end.velocity == 0 && abs(end.offset - 160.0) < 1e-12
        #expect(finishedExact)

        let fast = QuarticMomentum(initialVelocity: -5_000)
        let cappedFast = fast.duration == 2.0 && fast.totalOffset == -2_500
        #expect(cappedFast)
    }

    @MainActor
    @Test
    func pixelStepAccumulatorAndActionPreserveRemaindersAndResetOnReversal() throws {
        let rejectsZeroStep = PixelStepAccumulator(stepSize: 0) == nil
        let rejectsNaNStep = PixelStepAccumulator(stepSize: .nan) == nil
        #expect(rejectsZeroStep)
        #expect(rejectsNaNStep)

        var accumulator = try #require(PixelStepAccumulator(stepSize: 10))
        let first = accumulator.accumulate(4) == 0
        let second = accumulator.accumulate(4) == 0
        let third = accumulator.accumulate(4) == 1
        let remainderAfterStep = abs(accumulator.remainder - 2) < 1e-9
        #expect(first)
        #expect(second)
        #expect(third)
        #expect(remainderAfterStep)

        let multiStep = accumulator.accumulate(25) == 2
        let remainderAfterMulti = abs(accumulator.remainder - 7) < 1e-9
        #expect(multiStep)
        #expect(remainderAfterMulti)

        let reversedZero = accumulator.accumulate(-6) == 0
        let reversedRemainder = abs(accumulator.remainder + 6) < 1e-9
        #expect(reversedZero)
        #expect(reversedRemainder)

        var emitted: [Int] = []
        var action = try #require(PixelStepAction(stepSize: 10) { steps in emitted.append(steps) })
        let silentStep = action.receive(5) == 0 && emitted.isEmpty
        let emittedStep = action.receive(15) == 2 && emitted == [2]
        #expect(silentStep)
        #expect(emittedStep)
    }

    @MainActor
    @Test
    func framePacerWalksAllTiers120DownTo24AndPausesTo0Hz() {
        var state = FramePacerState()
        let tiersExact = FramePacerState.tiers == [120, 60, 40, 30, 24]
        let initial120 = state.recordFrame(duration: 0.004, activity: .active) == 120
        #expect(tiersExact)
        #expect(initial120)

        let tierAfter60 = (0..<12).reduce(120) { _, _ in state.recordFrame(duration: 0.012, activity: .active) } == 60
        let tierAfter40 = (0..<12).reduce(60) { _, _ in state.recordFrame(duration: 0.018, activity: .active) } == 40
        let tierAfter30 = (0..<12).reduce(40) { _, _ in state.recordFrame(duration: 0.024, activity: .active) } == 30
        let tierAfter24 = (0..<12).reduce(30) { _, _ in state.recordFrame(duration: 0.045, activity: .active) } == 24
        let cappedTo24 = state.recordFrame(duration: 0.002, activity: .throttled(hz: 30)) <= 30
        let recoveredTo120 = (0..<24).reduce(24) { _, _ in state.recordFrame(duration: 0.004, activity: .active) } == 120
        let pausedZero = state.recordFrame(duration: 0.050, activity: .paused) == 0
        let restoredWithoutCorruption = state.syncActivity(.active) == 120

        #expect(tierAfter60)
        #expect(tierAfter40)
        #expect(tierAfter30)
        #expect(tierAfter24)
        #expect(cappedTo24)
        #expect(recoveredTo120)
        #expect(pausedZero)
        #expect(restoredWithoutCorruption)

        let pacer = FramePacer { _, _ in }
        let startsAt120 = pacer.currentTierHz == 120
        pacer.updateActivity(.throttled(hz: 30))
        let throttledTo30 = pacer.currentTierHz == 30
        pacer.updateActivity(.paused)
        let pausedAt0Hz = pacer.currentTierHz == 0
        pacer.updateActivity(.active)
        let resumedAt120 = pacer.currentTierHz == 120
        #expect(startsAt120)
        #expect(throttledTo30)
        #expect(pausedAt0Hz)
        #expect(resumedAt120)
    }

    @MainActor
    @Test
    func residualScrollCurveStartsAtDeltaAndSettlesToZero() throws {
        let curve = ResidualScrollCurve(delta: 48, spring: .snappy)
        let startsAtDelta = curve.residual(at: 0) == 48
        let mid = curve.residual(at: curve.settlingDuration * 0.25)
        let decaysMonotonically = abs(mid) < 48
        let settledToZero = curve.residual(at: curve.settlingDuration + 0.1) == 0
        #expect(startsAtDelta)
        #expect(decaysMonotonically)
        #expect(settledToZero)

        let keyframe = curve.makeAdditiveAnimation(sampleCount: 16)
        let values = try #require(keyframe.values as? [Double])
        let additive = keyframe.isAdditive
        let startsAt48 = values.first == 48
        let endsAt0 = values.last == 0
        #expect(additive)
        #expect(startsAt48)
        #expect(endsAt0)
    }
}
