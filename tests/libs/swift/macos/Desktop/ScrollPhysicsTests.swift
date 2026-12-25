internal import CoreGraphics
internal import CustomDump
internal import Desktop
internal import Foundation
internal import PropertyBased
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
        #expect(abs(limited.offset(for: 100, dimension: 900) - 55 / (1 + 55.0 / 120)) < 1e-9)
    }

    // --- [VELOCITY]

    @Test func aSteadyPointerIsMeasuredCloserToItsSpeedWithEachSample() async {
        await propertyCheck(
            input: Gen.double(in: -4_000...4_000), Gen.double(in: 0...1), Gen.int(in: 0...20),
            perform: { speed, smoothing, count in
                let estimator = (0...count).map { Double($0) / 64 }.reduce(VelocityEstimator(.smoothed(weight: smoothing))) { estimator, time in
                    estimator.recording(CGPoint(x: speed * time, y: -2 * speed * time), at: time)
                }
                let reached = speed * (1 - pow(1 - smoothing, Double(count)))
                #expect(abs(estimator.velocity.dx - reached) < 1e-6)
                #expect(abs(estimator.velocity.dy + 2 * reached) < 1e-6)
            }, sourceLocation: #Testing::sourceLocation)
    }

    @Test(
        arguments: [
            (CGPoint(x: 30, y: 60), 1.375, true), (CGPoint(x: 30, y: 60), 1.376, false), (CGPoint(x: 30, y: 60), 1.125, false), (CGPoint(x: 30, y: 60), 1, false),
            (CGPoint(x: 30, y: 60), .infinity, false), (CGPoint(x: CGFloat.nan, y: 60), 1.25, false)
        ] as [(CGPoint, TimeInterval, Bool)]) func aPauseOrAnUnreadableSampleBringsThePointerToRest(location: CGPoint, time: TimeInterval, isMoving: Bool)
    {
        let estimator = VelocityEstimator(.smoothed(weight: 0.5, gap: 0.25)).recording(.zero, at: 1).recording(CGPoint(x: 10, y: 20), at: 1.125).recording(location, at: time)
        expectNoDifference(estimator.velocity != .zero, isMoving)
    }

    @Test func aWindowMeasuresFromItsFirstSampleToItsLast() {
        let samples = [(0, 0), (0.05, 10), (0.1, 40)] as [(Double, Double)]
        let estimator = samples.reduce(VelocityEstimator(.window(seconds: 0.08))) { estimator, sample in estimator.recording(CGPoint(x: sample.1, y: 0), at: sample.0) }
        #expect(abs(estimator.velocity.dx - 600) < 1e-6)
        expectNoDifference(estimator.velocity(releasedAt: CGPoint(x: 40, y: 0), time: 0.3), .zero)
    }
}
