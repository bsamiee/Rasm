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
    @Test func rubberBandStaysInsideItsLengthAndReturnsTheDistanceThatStretchedIt() async {
        await propertyCheck(
            input: Gen.double(in: -5_000...5_000), Gen.double(in: 1...4_000), Gen.double(in: 0.05...1),
            perform: { distance, length, resistance in
                let band = RubberBand(resistance: resistance)
                let offset = band.offset(for: distance, dimension: length)
                #expect(abs(offset) < length)
                expectNoDifference(band.offset(for: -distance, dimension: length), -offset)
                #expect(abs(band.inverseOffset(for: offset, dimension: length) - distance) < 1e-6 * max(1, abs(distance)))
                let step = 1e-3
                let slope = (band.offset(for: distance + step, dimension: length) - band.offset(for: distance - step, dimension: length)) / (2 * step)
                #expect(abs(distance) < 2 * step || abs(band.derivative(at: distance, dimension: length) - slope) < 1e-4)
            }, sourceLocation: #Testing::sourceLocation)
    }

    @Test(arguments: [(CGPoint(x: 110, y: 60), CGPoint(x: 110, y: 60)), (CGPoint(x: 410, y: -60), CGPoint(x: 310, y: -20)), (CGPoint(x: -190, y: 180), CGPoint(x: -90, y: 140))])
    func rubberBandClampsEachAxisUsingItsOwnExtent(proposed: CGPoint, expected: CGPoint) {
        let limits = CGRect(x: 10, y: 20, width: 200, height: 80)
        expectNoDifference(RubberBand(resistance: 1).clampedPoint(proposed, within: limits, viewport: limits.size), expected)
    }

    @Test func contentSmallerThanItsViewStillResists() {
        let still = CGRect(x: 0, y: 0, width: 0, height: 0)
        expectNoDifference(RubberBand(resistance: 1).clampedPoint(CGPoint(x: 100, y: 0), within: still, viewport: CGSize(width: 100, height: 50)), CGPoint(x: 50, y: 0))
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

    @Test func residualScrollCurveStartsAtDeltaAndReturnsToZero() {
        let curve = ResidualScrollCurve(delta: 48, spring: .snappy)
        expectNoDifference(curve.residual(at: 0), 48)
        #expect(abs(curve.residual(at: curve.restDuration * 0.25)) < 48)
        expectNoDifference(curve.residual(at: curve.restDuration + 0.1), 0)
    }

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

    @Test func framePacerCountsActiveTimeAloneAtTheRateItsActivityAllows() throws {
        var state = FramePacerState(preferredFrameRateRange: CAFrameRateRange(minimum: 80, maximum: 120, preferred: 96))
        let ticks: [(elapsed: TimeInterval, duration: TimeInterval, hz: Int)?] = [
            state.recordFrame(timestamp: 16, targetTimestamp: 16.015625), state.recordFrame(timestamp: 16.03125, targetTimestamp: 16.046875),
            state.recordFrame(timestamp: 16.03125, targetTimestamp: 16.04),
            {
                state.setPaused(true)
                return state.recordFrame(timestamp: 20, targetTimestamp: 20.015625)
            }(),
            {
                state.setPaused(false)
                state.updateActivity(.throttled(hz: 47))
                return state.recordFrame(timestamp: 32, targetTimestamp: 32.015625)
            }(),
            {
                state.updateActivity(.paused)
                return state.recordFrame(timestamp: 33, targetTimestamp: 33.015625)
            }(),
            {
                state.updateActivity(.active)
                return state.recordFrame(timestamp: 34, targetTimestamp: 34.015625)
            }(),
            {
                state.reset()
                return state.recordFrame(timestamp: 40, targetTimestamp: 40.015625)
            }()
        ].map { tick in tick.map { ($0.elapsed, $0.duration, $0.targetHz) } }
        expectNoDifference(ticks.map(\.?.elapsed), [0.015625, 0.046875, nil, nil, 0.0625, nil, 0.078125, 0.015625])
        expectNoDifference(ticks.map(\.?.duration), [0.015625, 0.03125, nil, nil, 0.015625, nil, 0.015625, 0.015625])
        expectNoDifference(ticks.map(\.?.hz), [96, 96, nil, nil, 47, nil, 96, 96])
    }

    @Test func aFrameWithoutAPreferredRateRunsAtTheRateOfItsOwnInterval() {
        var state = FramePacerState()
        expectNoDifference(state.recordFrame(timestamp: 16, targetTimestamp: 16.015625)?.targetHz, 64)
        expectNoDifference(state.recordFrame(timestamp: 16.03125, targetTimestamp: 16.046875)?.targetHz, 64)
    }
}
