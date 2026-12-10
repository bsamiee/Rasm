internal import CoreGraphics
internal import Motion
internal import QuartzCore
internal import SwiftUI
internal import Testing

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

        let canvasBand = RubberBand(resistance: 0.55)
        let distance = 80.0
        let epsilon = 1e-6
        let numericalDerivative =
            (canvasBand.offset(for: distance + epsilon, dimension: 200)
                - canvasBand.offset(for: distance - epsilon, dimension: 200)) / (2 * epsilon)
        #expect(abs(canvasBand.derivative(at: distance, dimension: 200) - numericalDerivative) < 1e-5)
        #expect(canvasBand.derivative(at: -distance, dimension: 200) == canvasBand.derivative(at: distance, dimension: 200))
        #expect(canvasBand.derivative(at: 0, dimension: 200) == 0.55)
    }

    @Test
    func rubberBandClampsEachAxisUsingItsOwnExtent() {
        let band = RubberBand(resistance: 1)
        let limits = CGRect(x: 10, y: 20, width: 200, height: 80)
        #expect(band.clampedPoint(CGPoint(x: 110, y: 60), within: limits) == CGPoint(x: 110, y: 60))
        #expect(band.clampedPoint(CGPoint(x: 410, y: -60), within: limits) == CGPoint(x: 310, y: -20))
        #expect(band.clampedPoint(CGPoint(x: -190, y: 180), within: limits) == CGPoint(x: -90, y: 140))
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

    @Test
    func framePacerUsesPolicyCadenceAndPreferredRangeOverride() throws {
        var state = FramePacerState()
        let active = try #require(state.frameRateRange)
        #expect(active.minimum == 60)
        #expect(active.maximum == 120)
        #expect(active.preferred == 120)

        let firstTick = try #require(state.recordFrame(timestamp: 10, targetTimestamp: 10.125))
        #expect(firstTick.timestamp == 10)
        #expect(firstTick.targetTimestamp == 10.125)
        #expect(firstTick.duration == 0.125)
        #expect(firstTick.targetHz == 120)
        #expect(state.frameRateRange == active)

        let customRange = CAFrameRateRange(minimum: 80, maximum: 120, preferred: 96)
        state.updatePreferredFrameRateRange(customRange)
        #expect(state.frameRateRange == customRange)
        let customTick = try #require(state.recordFrame(timestamp: 10.125, targetTimestamp: 10.25))
        #expect(customTick.targetHz == 96)

        state.updateActivity(.throttled(hz: 47))
        let throttled = try #require(state.frameRateRange)
        #expect(throttled.minimum == 47)
        #expect(throttled.maximum == 47)
        #expect(throttled.preferred == 47)
        let throttledTick = try #require(state.recordFrame(timestamp: 10.25, targetTimestamp: 10.375))
        #expect(throttledTick.targetHz == 47)

        state.updateActivity(.paused)
        #expect(state.frameRateRange == nil)
        state.updateActivity(.active)
        #expect(state.frameRateRange == customRange)
    }

    @Test
    func framePacerTracksSkippedFramesAndExcludesPausedTime() throws {
        var state = FramePacerState()
        let firstFrame = state.recordFrame(timestamp: 16, targetTimestamp: 16.015625)
        let first = try #require(firstFrame)
        #expect(first.timestamp == 16)
        #expect(first.elapsed == 0.015625)
        #expect(first.duration == 0.015625)
        #expect(first.targetTimestamp == 16.015625)
        #expect(first.targetHz == 120)

        let skippedFrame = state.recordFrame(timestamp: 16.03125, targetTimestamp: 16.046875)
        let skipped = try #require(skippedFrame)
        #expect(skipped.elapsed == 0.046875)
        #expect(skipped.duration == 0.03125)

        let reversed = state.recordFrame(timestamp: 16.03125, targetTimestamp: 16.04)
        #expect(reversed == nil)
        #expect(state.elapsed == skipped.elapsed)

        state.setPaused(true)
        #expect(state.isEffectivelyPaused)
        #expect(state.activity == .active)
        #expect(state.recordFrame(timestamp: 20, targetTimestamp: 20.015625) == nil)
        state.setPaused(false)
        #expect(!state.isEffectivelyPaused)

        state.updateActivity(.paused)
        let paused = state.recordFrame(timestamp: 24, targetTimestamp: 24.015625)
        #expect(paused == nil)
        #expect(state.elapsed == skipped.elapsed)

        state.updateActivity(.throttled(hz: 64))
        let resumedFrame = state.recordFrame(timestamp: 32, targetTimestamp: 32.015625)
        let resumed = try #require(resumedFrame)
        #expect(resumed.elapsed == 0.0625)
        #expect(resumed.duration == 0.015625)
        #expect(resumed.targetHz == 64)

        state.reset()
        let restartedFrame = state.recordFrame(timestamp: 40, targetTimestamp: 40.015625)
        let restarted = try #require(restartedFrame)
        #expect(restarted.elapsed == 0.015625)
        #expect(state.activity == .throttled(hz: 64))
    }

    @MainActor
    @Test
    func residualScrollCurveStartsAtDeltaAndReturnsToZero() throws {
        let curve = ResidualScrollCurve(delta: 48, spring: .snappy)
        let startsAtDelta = curve.residual(at: 0) == 48
        let mid = curve.residual(at: curve.restDuration * 0.25)
        let decaysMonotonically = abs(mid) < 48
        let endsAtZero = curve.residual(at: curve.restDuration + 0.1) == 0
        #expect(startsAtDelta)
        #expect(decaysMonotonically)
        #expect(endsAtZero)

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
