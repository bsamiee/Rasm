internal import CoreGraphics
internal import CustomDump
internal import Testing
internal import WindowLayout

// --- [OPERATIONS] ----------------------------------------------------------------------

@Suite struct ResizeAndDynamicsRegressionTests {
    @Test func sharedCornersFollowBothEdgesAndPreserveGaps() {
        let frames = [
            1: CGRect(x: 0, y: 0, width: 300, height: 250), 2: CGRect(x: 304, y: 0, width: 300, height: 250), 3: CGRect(x: 0, y: 253, width: 300, height: 300),
            4: CGRect(x: 304, y: 253, width: 300, height: 300), 5: CGRect(x: 650, y: 253, width: 150, height: 300)
        ]
        let resized = frames.resizingCooperatively(1, to: CGRect(x: 0, y: 0, width: 360, height: 290), in: CGRect(x: 0, y: 0, width: 800, height: 553))
        expectNoDifference(resized[2], CGRect(x: 364, y: 0, width: 240, height: 250))
        expectNoDifference(resized[3], CGRect(x: 0, y: 293, width: 300, height: 260))
        expectNoDifference(resized[4], CGRect(x: 364, y: 293, width: 240, height: 260))
        expectNoDifference(resized[5], frames[5])
    }

    @Test func narrowestSiblingClampsAnchorWithoutMovingOppositeEdges() {
        let frames = [
            1: CGRect(x: 200, y: 180, width: 300, height: 320), 2: CGRect(x: 0, y: 0, width: 195, height: 176), 3: CGRect(x: 0, y: 180, width: 195, height: 320),
            4: CGRect(x: 505, y: 180, width: 160, height: 320), 5: CGRect(x: 505, y: 180, width: 295, height: 320)
        ]
        let resized = frames.resizingCooperatively(1, to: CGRect(x: 20, y: 30, width: 680, height: 470), in: CGRect(x: 0, y: 0, width: 800, height: 600), minSize: CGSize(width: 120, height: 90))
        expectNoDifference(resized[1], CGRect(x: 125, y: 94, width: 415, height: 406))
        expectNoDifference(resized[2], CGRect(x: 0, y: 0, width: 120, height: 90))
        expectNoDifference(resized[3], CGRect(x: 0, y: 180, width: 120, height: 320))
        expectNoDifference(resized[4], CGRect(x: 545, y: 180, width: 120, height: 320))
        expectNoDifference(resized[5], CGRect(x: 545, y: 180, width: 255, height: 320))
    }

    @Test(arguments: [0.35, 1.0, 2.5]) func springReportsTheDerivativeOfItsDisplacement(dampingRatio: Double) {
        let dynamics = StripDynamicsPolicy(response: 0.8, dampingRatio: dampingRatio)
        let state = { (time: Double) -> (displacement: Double, velocity: Double) in dynamics.spring(displacement: -55, velocity: -28, at: time) }
        let time = 0.25
        let step = 1e-5
        let derivative = (state(time + step).displacement - state(time - step).displacement) / (2 * step)
        let initialVelocityError: Double = abs(state(0).velocity + 28)
        let derivativeError: Double = abs(state(time).velocity - derivative)
        let tightTolerance: Double = 1e-9
        let derivativeTolerance: Double = 1e-4
        expectNoDifference(state(0).displacement, -55)
        #expect(initialVelocityError < tightTolerance)
        #expect(derivativeError < derivativeTolerance)
    }

    @Test func customPolicyControlsAllFourStripDynamics() {
        let policy = StripDynamicsPolicy(
            response: 0.7, dampingRatio: 0.4, settlingThreshold: 3, decelerationRate: 0.995, velocityHistoryWindow: 0.2, overscrollLimit: 60, overscrollRubberBandFactor: 0.6)
        expectNoDifference(policy.angularFrequency, 2 * Double.pi / 0.7)
        expectNoDifference(policy.springDuration(displacement: 2, velocity: 0), 0)
        let velocityError: Double = abs(policy.coast(velocity: 300, at: 0.001).velocity - 298.5)
        let velocityTolerance: Double = 1e-9
        #expect(velocityError < velocityTolerance)
        let tracker = SwipeVelocityTracker(policy: policy).recording(position: 3, at: 0).recording(position: 27, at: 0.12)
        let trackerError: Double = abs(tracker.estimatedVelocity - 200)
        let trackerTolerance: Double = 1e-6
        #expect(trackerError < trackerTolerance)
        expectNoDifference(policy.rubberBand(200, within: 0...100), 130)
        expectNoDifference(policy.rubberBand(-100, within: 0...100), -30)
        expectNoDifference(policy.rubberBand(70, within: 0...100), 70)
    }

    @Test func verySlowOverdampedSpringRemainsSettledAfterReturnedDuration() {
        let dynamics = StripDynamicsPolicy(response: 1, dampingRatio: 25, settlingThreshold: 0.25)
        let duration = dynamics.springDuration(displacement: 4000, velocity: 0)
        let settledPosition: Double = abs(dynamics.spring(displacement: 4000, velocity: 0, at: duration).displacement)
        let laterPosition: Double = abs(dynamics.spring(displacement: 4000, velocity: 0, at: duration + 10).displacement)
        let minDuration: Double = 8
        let settledLimit: Double = 0.25
        #expect(duration.isFinite)
        #expect(duration > minDuration)
        #expect(settledPosition <= settledLimit)
        #expect(laterPosition <= settledLimit)
    }
}
