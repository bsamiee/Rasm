internal import CoreGraphics
internal import CustomDump
internal import Desktop
internal import SwiftUI
internal import Testing

// --- [TESTS] ---------------------------------------------------------------------------

struct ResizeAndDynamicsRegressionTests {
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
        let resized = frames.resizingCooperatively(
            1, to: CGRect(x: 20, y: 30, width: 680, height: 470), in: CGRect(x: 0, y: 0, width: 800, height: 600), minimumSize: { _ in CGSize(width: 120, height: 90) })
        expectNoDifference(resized[1], CGRect(x: 125, y: 94, width: 415, height: 406))
        expectNoDifference(resized[2], CGRect(x: 0, y: 0, width: 120, height: 90))
        expectNoDifference(resized[3], CGRect(x: 0, y: 180, width: 120, height: 320))
        expectNoDifference(resized[4], CGRect(x: 545, y: 180, width: 120, height: 320))
        expectNoDifference(resized[5], CGRect(x: 545, y: 180, width: 255, height: 320))
    }

    @Test(arguments: [0.35, 1.0, 2.5]) func springReportsTheDerivativeOfItsDisplacement(dampingRatio: Double) {
        let spring = StripDynamicsPolicy(response: 0.8, dampingRatio: dampingRatio).spring
        let state = { (time: Double) -> (position: Double, velocity: Double) in spring.motionSample(from: -55, to: 0, velocity: -28, at: time) }
        let time = 0.25
        let step = 1e-5
        let derivative = (state(time + step).position - state(time - step).position) / (2 * step)
        let derivativeError: Double = abs(state(time).velocity - derivative)
        let start = state(0)
        expectNoDifference([start.position, start.velocity], [-55, -28])
        #expect(derivativeError < 1e-4)
    }

    @Test func customPolicyControlsAllFourStripDynamics() {
        let policy = StripDynamicsPolicy(
            response: 0.7, dampingRatio: 0.4, settlingThreshold: 3, decelerationRate: 0.995, velocityHistoryWindow: 0.2, overscrollLimit: 60, overscrollRubberBandFactor: 0.6)
        let velocityError: Double = abs(policy.deceleration.velocity(300, at: 0.001) - 298.5)
        #expect(velocityError < 1e-9)
        let tracker = SwipeVelocityTracker(window: policy.velocityHistoryWindow).recording(position: 3, at: 0)
        let trackerError: Double = abs(tracker.velocity(releasedAt: 27, time: 0.12) - 200)
        #expect(trackerError < 1e-6)
        expectNoDifference(tracker.velocity(releasedAt: 27, time: 0.3, fallback: 5), 5)
        expectNoDifference(policy.rubberBand(200, within: 0...100), 130)
        expectNoDifference(policy.rubberBand(-100, within: 0...100), -30)
        expectNoDifference(policy.rubberBand(70, within: 0...100), 70)
    }

    @Test(arguments: [(0.35, 1.0, -400.0), (0.8, 0.35, 900.0), (1.0, 25.0, 4000.0)]) func springsStaySettledAfterTheirSettlingDuration(response: Double, dampingRatio: Double, distance: Double) {
        let dynamics = StripDynamicsPolicy(response: response, dampingRatio: dampingRatio)
        let duration = dynamics.spring.settlingDuration(fromValue: distance, toValue: 0, initialVelocity: 0, epsilon: dynamics.settlingThreshold)
        let farthest =
            (0...100).map { (step: Int) -> Double in abs(dynamics.spring.motionSample(from: distance, to: 0, velocity: 0, at: duration * (1 + Double(step) / 100)).position) }.max() ?? .infinity
        #expect(duration.isFinite)
        #expect(farthest <= dynamics.settlingThreshold)
    }
}
