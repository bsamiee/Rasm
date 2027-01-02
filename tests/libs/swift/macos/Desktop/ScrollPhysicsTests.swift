internal import CoreGraphics
internal import CustomDump
internal import Foundation
internal import Interface
internal import PropertyBased
internal import SwiftUI
internal import Testing

// --- [TESTS] ---------------------------------------------------------------------------

struct ScrollPhysicsTests {

    // --- [RUBBER_BAND]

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
        expectNoDifference(RubberBand(resistance: 1).clampedPoint(CGPoint(x: 100, y: 0), within: .zero, viewport: CGSize(width: 100, height: 50)), CGPoint(x: 50, y: 0))
    }

    @Test func aLimitReplacesTheLengthOfTheView() {
        let (limited, free) = (RubberBand(resistance: 0.55, limit: 120), RubberBand(resistance: 0.55))
        expectNoDifference([80, 900].map { length in limited.offset(for: 100, dimension: length) }, Array(repeating: free.offset(for: 100, dimension: 120), count: 2))
        let expected: Double = 6_600.0 / 175
        let difference: Double = limited.offset(for: 100, dimension: 900) - expected
        #expect(abs(difference) < 1e-9)
    }

    // --- [VELOCITY]

    @Test func aSteadyPointerIsMeasuredCloserToItsSpeedWithEachSample() async {
        await propertyCheck(
            input: Gen.double(in: -4_000...4_000), Gen.double(in: 0...1), Gen.int(in: 0...20),
            perform: { speed, smoothing, count in
                let times = (0...count).map { index in Double(index) / 64 }
                let resting = VelocityEstimator<CGPoint.AnimatableData>(.smoothed(weight: smoothing))
                let estimator = times.reduce(resting) { estimator, time in
                    let distance: Double = speed * time
                    return estimator.recording(CGPoint(x: distance, y: -2 * distance), at: .seconds(time))
                }
                let reached: Double = speed * (1 - pow(1 - smoothing, Double(count)))
                let error = CGVector(dx: estimator.velocity.dx - reached, dy: estimator.velocity.dy + 2 * reached)
                #expect(abs(error.dx) < 1e-6)
                #expect(abs(error.dy) < 1e-6)
            }, sourceLocation: #Testing::sourceLocation)
    }

    @Test(
        arguments: [
            (CGPoint(x: 30, y: 60), Duration.milliseconds(1_375), true), (CGPoint(x: 30, y: 60), .milliseconds(1_376), false), (CGPoint(x: 30, y: 60), .milliseconds(1_125), false),
            (CGPoint(x: 30, y: 60), .milliseconds(1_125) + .microseconds(10), false), (CGPoint(x: 30, y: 60), .seconds(1), false), (CGPoint(x: CGFloat.nan, y: 60), .milliseconds(1_250), false)
        ] as [(CGPoint, Duration, Bool)]) func aPauseOrAnUnreadableSampleBringsThePointerToRest(location: CGPoint, time: Duration, isMoving: Bool)
    {
        let estimator = VelocityEstimator<CGPoint.AnimatableData>(.smoothed(weight: 0.5, gap: .milliseconds(250))).recording(.zero, at: .seconds(1)).recording(
            CGPoint(x: 10, y: 20), at: .milliseconds(1_125)
        ).recording(location, at: time)
        expectNoDifference(estimator.velocity != .zero, isMoving)
    }

    @Test func aWindowMeasuresFromItsFirstSampleToItsLast() {
        let samples: [(Duration, Double)] = [(.zero, 0), (.milliseconds(50), 10), (.milliseconds(100), 40)]
        let estimator = samples.reduce(VelocityEstimator<CGPoint.AnimatableData>(.window(.milliseconds(80)))) { estimator, sample in estimator.recording(CGPoint(x: sample.1, y: 0), at: sample.0) }
        #expect(abs(estimator.velocity.dx - 600) < 1e-6)
        expectNoDifference(estimator.velocity(releasedAt: CGPoint(x: 40, y: 0), time: .milliseconds(300)), .zero)
    }

    @Test(arguments: [VelocityEstimation.window(.milliseconds(80)), .smoothed(weight: 1, gap: .milliseconds(80))]) func releaseVelocityKeepsTheInclusiveDeadlineAndDropsJustPastIt(
        method: VelocityEstimation
    ) throws {
        let moving = VelocityEstimator<CGPoint.AnimatableData>(method).recording(.zero, at: .milliseconds(120))
        let exact = try #require(moving.velocity(releasedAt: CGPoint(x: 8, y: 0), time: .milliseconds(200)))
        #expect(abs(exact.dx - 100) < 1e-9)
        expectNoDifference(moving.velocity(releasedAt: CGPoint(x: 8, y: 0), time: .milliseconds(200) + .nanoseconds(1)), nil)

        let stationary = VelocityEstimator<CGPoint.AnimatableData>(method).recording(.zero, at: .milliseconds(40)).recording(CGPoint(x: 8, y: 0), at: .milliseconds(120))
        let held = try #require(stationary.velocity(releasedAt: CGPoint(x: 8, y: 0), time: .milliseconds(200)))
        #expect(abs(held.dx - 100) < 1e-9)
        expectNoDifference(stationary.velocity(releasedAt: CGPoint(x: 8, y: 0), time: .milliseconds(200) + .nanoseconds(1)), .zero)
    }
}
