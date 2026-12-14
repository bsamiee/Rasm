internal import CoreGraphics
internal import CustomDump
internal import Interface
internal import QuartzCore
internal import SwiftUI
internal import Testing

// --- [OPERATIONS] ----------------------------------------------------------------------

@Suite struct ScrollMotionTests {
    @Test func rubberBandSatisfiesSymmetryBoundsAndRoundTrip() {
        let band = RubberBand.standard
        expectNoDifference(band.offset(for: 0, dimension: 400), 0)
        expectNoDifference(band.offset(for: 120, dimension: 0), 0)
        expectNoDifference(band.inverseOffset(for: 20, dimension: -10), 0)

        let positive = band.offset(for: 120, dimension: 400)
        let negative = band.offset(for: -120, dimension: 400)
        #expect(positive > 0)
        #expect(positive < 400)
        expectNoDifference(negative, -positive)

        #expect(band.offset(for: 1_000_000, dimension: 400) < 400)
        let recoveredPositive = band.inverseOffset(for: positive, dimension: 400)
        let recoveredNegative = band.inverseOffset(for: negative, dimension: 400)
        #expect(abs(recoveredPositive - 120) < 1e-9)
        #expect(abs(recoveredNegative + 120) < 1e-9)
        #expect(band.inverseOffset(for: 400, dimension: 400).isFinite)

        let canvasBand = RubberBand(resistance: 0.55)
        let distance = 80.0
        let epsilon = 1e-6
        let numericalDerivative = (canvasBand.offset(for: distance + epsilon, dimension: 200) - canvasBand.offset(for: distance - epsilon, dimension: 200)) / (2 * epsilon)
        #expect(abs(canvasBand.derivative(at: distance, dimension: 200) - numericalDerivative) < 1e-5)
        expectNoDifference(canvasBand.derivative(at: -distance, dimension: 200), canvasBand.derivative(at: distance, dimension: 200))
        expectNoDifference(canvasBand.derivative(at: 0, dimension: 200), 0.55)
    }

    @Test func rubberBandClampsEachAxisUsingItsOwnExtent() {
        let band = RubberBand(resistance: 1)
        let limits = CGRect(x: 10, y: 20, width: 200, height: 80)
        expectNoDifference(band.clampedPoint(CGPoint(x: 110, y: 60), within: limits), CGPoint(x: 110, y: 60))
        expectNoDifference(band.clampedPoint(CGPoint(x: 410, y: -60), within: limits), CGPoint(x: 310, y: -20))
        expectNoDifference(band.clampedPoint(CGPoint(x: -190, y: 180), within: limits), CGPoint(x: -90, y: 140))
    }

    @Test func quarticMomentumReachesExactStopWithinMaxDuration() {
        let moderate = QuarticMomentum(initialVelocity: 800)
        #expect(abs(moderate.duration - 0.8) < 1e-12)
        #expect(abs(moderate.totalOffset - 160.0) < 1e-12)

        let beforeStart = moderate.sample(at: -0.1)
        let start = moderate.sample(at: 0)
        expectNoDifference(start.offset, 0)
        expectNoDifference(start.velocity, 800)
        #expect(!start.isFinished)
        expectNoDifference(beforeStart, start)

        let mid = moderate.sample(at: 0.4)
        #expect(abs(mid.velocity - 100.0) < 1e-9)
        #expect(abs(mid.offset - 150.0) < 1e-9)

        let end = moderate.sample(at: 0.8)
        #expect(end.isFinished)
        expectNoDifference(end.velocity, 0)
        #expect(abs(end.offset - 160.0) < 1e-12)

        let fast = QuarticMomentum(initialVelocity: -5_000)
        expectNoDifference(fast.duration, 2.0)
        expectNoDifference(fast.totalOffset, -2_500)
    }

    @MainActor @Test func pixelStepAccumulatorAndActionPreserveRemaindersAndResetOnReversal() throws {
        expectNoDifference(PixelStepAccumulator(stepSize: 0), nil)
        expectNoDifference(PixelStepAccumulator(stepSize: .nan), nil)

        var accumulator = try #require(PixelStepAccumulator(stepSize: 10))
        let steps = (0..<3).map { _ in accumulator.accumulate(4) }
        expectNoDifference(steps, [0, 0, 1])
        expectNoDifference(accumulator.remainder, 2)

        expectNoDifference(accumulator.accumulate(25), 2)
        #expect(abs(accumulator.remainder - 7) < 1e-9)

        expectNoDifference(accumulator.accumulate(-6), 0)
        #expect(abs(accumulator.remainder + 6) < 1e-9)

        var emitted: [Int] = []
        var action = try #require(PixelStepAction(stepSize: 10) { steps in emitted.append(steps) })
        expectNoDifference(action.receive(5), 0)
        #expect(emitted.isEmpty)
        expectNoDifference(action.receive(15), 2)
        expectNoDifference(emitted, [2])
    }

    @Test func framePacerUsesPolicyCadenceAndPreferredRangeOverride() throws {
        var state = FramePacerState()
        expectNoDifference(state.frameRateRange, nil)

        let firstTickFrame = state.recordFrame(timestamp: 10, targetTimestamp: 10.125)
        let firstTick = try #require(firstTickFrame)
        expectNoDifference(firstTick.timestamp, 10)
        expectNoDifference(firstTick.targetTimestamp, 10.125)
        expectNoDifference(firstTick.duration, 0.125)
        expectNoDifference(firstTick.targetHz, 8)
        expectNoDifference(state.frameRateRange, nil)

        let customRange = CAFrameRateRange(minimum: 80, maximum: 120, preferred: 96)
        state.updatePreferredFrameRateRange(customRange)
        expectNoDifference(state.frameRateRange, customRange)
        let customTickFrame = state.recordFrame(timestamp: 10.125, targetTimestamp: 10.25)
        let customTick = try #require(customTickFrame)
        expectNoDifference(customTick.targetHz, 96)

        state.updateActivity(.throttled(hz: 47))
        let throttled = try #require(state.frameRateRange)
        expectNoDifference(throttled, CAFrameRateRange(minimum: 47, maximum: 47, preferred: 47))
        let throttledTickFrame = state.recordFrame(timestamp: 10.25, targetTimestamp: 10.375)
        let throttledTick = try #require(throttledTickFrame)
        expectNoDifference(throttledTick.targetHz, 47)

        state.updateActivity(.paused)
        expectNoDifference(state.frameRateRange, nil)
        state.updateActivity(.active)
        expectNoDifference(state.frameRateRange, customRange)
    }

    @Test func framePacerTracksSkippedFramesAndExcludesPausedTime() throws {
        var state = FramePacerState()
        let firstFrame = state.recordFrame(timestamp: 16, targetTimestamp: 16.015625)
        let first = try #require(firstFrame)
        expectNoDifference(first.timestamp, 16)
        expectNoDifference(first.elapsed, 0.015625)
        expectNoDifference(first.duration, 0.015625)
        expectNoDifference(first.targetTimestamp, 16.015625)
        expectNoDifference(first.targetHz, 64)

        let skippedFrame = state.recordFrame(timestamp: 16.03125, targetTimestamp: 16.046875)
        let skipped = try #require(skippedFrame)
        expectNoDifference(skipped.elapsed, 0.046875)
        expectNoDifference(skipped.duration, 0.03125)

        let reversed = state.recordFrame(timestamp: 16.03125, targetTimestamp: 16.04)
        expectNoDifference(reversed, nil)
        expectNoDifference(state.elapsed, skipped.elapsed)

        state.setPaused(true)
        #expect(state.isEffectivelyPaused)
        expectNoDifference(state.activity, .active)
        expectNoDifference(state.recordFrame(timestamp: 20, targetTimestamp: 20.015625), nil)
        state.setPaused(false)
        #expect(!state.isEffectivelyPaused)

        state.updateActivity(.paused)
        let paused = state.recordFrame(timestamp: 24, targetTimestamp: 24.015625)
        expectNoDifference(paused, nil)
        expectNoDifference(state.elapsed, skipped.elapsed)

        state.updateActivity(.throttled(hz: 64))
        let resumedFrame = state.recordFrame(timestamp: 32, targetTimestamp: 32.015625)
        let resumed = try #require(resumedFrame)
        expectNoDifference(resumed.elapsed, 0.0625)
        expectNoDifference(resumed.duration, 0.015625)
        expectNoDifference(resumed.targetHz, 64)

        state.reset()
        let restartedFrame = state.recordFrame(timestamp: 40, targetTimestamp: 40.015625)
        let restarted = try #require(restartedFrame)
        expectNoDifference(restarted.elapsed, 0.015625)
        expectNoDifference(state.activity, .throttled(hz: 64))
    }

    @MainActor @Test func residualScrollCurveStartsAtDeltaAndReturnsToZero() throws {
        let curve = ResidualScrollCurve(delta: 48, spring: .snappy)
        expectNoDifference(curve.residual(at: 0), 48)
        let mid = curve.residual(at: curve.restDuration * 0.25)
        #expect(abs(mid) < 48)
        expectNoDifference(curve.residual(at: curve.restDuration + 0.1), 0)

        let keyframe = curve.makeAdditiveAnimation(sampleCount: 16)
        let values = try #require(keyframe.values as? [Double])
        #expect(keyframe.isAdditive)
        expectNoDifference(values.first, 48)
        expectNoDifference(values.last, 0)
    }
}
