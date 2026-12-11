internal import CoreGraphics
internal import CustomDump
internal import Testing
internal import WindowLayout

// --- [OPERATIONS] ----------------------------------------------------------------------

@Suite
struct ResizeAndDynamicsRegressionTests {
    @Test
    func sharedCornersFollowBothEdgesAndPreserveGaps() {
        let frames = [
            1: CGRect(x: 0, y: 0, width: 300, height: 250),
            2: CGRect(x: 304, y: 0, width: 300, height: 250),
            3: CGRect(x: 0, y: 253, width: 300, height: 300),
            4: CGRect(x: 304, y: 253, width: 300, height: 300),
            5: CGRect(x: 650, y: 253, width: 150, height: 300),
        ]
        let resized = CooperativeResizeSolver.resize(
            anchorID: 1,
            to: CGRect(x: 0, y: 0, width: 360, height: 290),
            among: frames,
            in: CGRect(x: 0, y: 0, width: 800, height: 553),
        )
        expectNoDifference(resized[2], CGRect(x: 364, y: 0, width: 240, height: 250))
        expectNoDifference(resized[3], CGRect(x: 0, y: 293, width: 300, height: 260))
        expectNoDifference(resized[4], CGRect(x: 364, y: 293, width: 240, height: 260))
        expectNoDifference(resized[5], frames[5])
    }

    @Test
    func narrowestSiblingClampsAnchorWithoutMovingOppositeEdges() {
        let frames = [
            1: CGRect(x: 200, y: 180, width: 300, height: 320),
            2: CGRect(x: 0, y: 0, width: 195, height: 176),
            3: CGRect(x: 0, y: 180, width: 195, height: 320),
            4: CGRect(x: 505, y: 180, width: 160, height: 320),
            5: CGRect(x: 505, y: 180, width: 295, height: 320),
        ]
        let resized = CooperativeResizeSolver.resize(
            anchorID: 1,
            to: CGRect(x: 20, y: 30, width: 680, height: 470),
            among: frames,
            in: CGRect(x: 0, y: 0, width: 800, height: 600),
            minSize: CGSize(width: 120, height: 90),
        )
        expectNoDifference(resized[1], CGRect(x: 125, y: 94, width: 415, height: 406))
        expectNoDifference(resized[2], CGRect(x: 0, y: 0, width: 120, height: 90))
        expectNoDifference(resized[3], CGRect(x: 0, y: 180, width: 120, height: 320))
        expectNoDifference(resized[4], CGRect(x: 545, y: 180, width: 120, height: 320))
        expectNoDifference(resized[5], CGRect(x: 545, y: 180, width: 255, height: 320))
    }

    @Test(arguments: [0.35, 1.0, 2.5])
    func oscillatorReportsTheDerivativeOfItsPosition(dampingRatio: Double) {
        let spring = SpringOscillator(value: 15, target: 70, velocity: -28, response: 0.8, dampingRatio: dampingRatio)
        let time = 0.25
        let step = 1e-5
        let derivative = (spring.position(at: time + step) - spring.position(at: time - step)) / (2 * step)
        let initialVelocityError: Double = abs(spring.velocity(at: 0) + 28)
        let derivativeError: Double = abs(spring.velocity(at: time) - derivative)
        let tightTolerance: Double = 1e-9
        let derivativeTolerance: Double = 1e-4
        expectNoDifference(spring.position(at: 0), 15)
        #expect(initialVelocityError < tightTolerance)
        #expect(derivativeError < derivativeTolerance)
    }

    @Test
    func customPolicyControlsAllFourStripDynamics() {
        let policy = StripDynamicsPolicy(
            response: 0.7,
            dampingRatio: 0.4,
            settlingThreshold: 3,
            decelerationRate: 0.995,
            velocityHistoryWindow: 0.2,
            overscrollLimit: 60,
            overscrollRubberBandFactor: 0.6,
        )
        let spring = SpringOscillator(value: 2, target: 0, policy: policy)
        expectNoDifference(spring.angularFrequency, 2 * Double.pi / 0.7)
        expectNoDifference(spring.dampingRatio, 0.4)
        expectNoDifference(spring.settlingDuration(), 0)
        expectNoDifference(spring.offsetBy(12).settlingDuration(), 0)
        let curve = DecelerationCurve(initialValue: 40, initialVelocity: 300, policy: policy)
        let velocityError: Double = abs(curve.velocity(at: 0.001) - 298.5)
        let velocityTolerance: Double = 1e-9
        #expect(velocityError < velocityTolerance)
        let tracker = SwipeVelocityTracker(policy: policy)
            .recording(position: 3, at: 0)
            .recording(position: 27, at: 0.12)
        let trackerError: Double = abs(tracker.estimatedVelocity - 200)
        let trackerTolerance: Double = 1e-6
        #expect(trackerError < trackerTolerance)
        expectNoDifference(StripOverscroll.rubberBand(offset: 200, within: 0...100, policy: policy), 130)
        expectNoDifference(StripOverscroll.rubberBand(offset: -100, within: 0...100, policy: policy), -30)
        expectNoDifference(StripOverscroll.rubberBand(offset: 70, within: 0...100, policy: policy), 70)
    }

    @Test
    func verySlowOverdampedSpringRemainsSettledAfterReturnedDuration() {
        let spring = SpringOscillator(value: 4000, target: 0, response: 1, dampingRatio: 25)
        let duration = spring.settlingDuration(threshold: 0.25)
        let settledPosition: Double = abs(spring.position(at: duration))
        let laterPosition: Double = abs(spring.position(at: duration + 10))
        let minDuration: Double = 8
        let settledLimit: Double = 0.25
        #expect(duration.isFinite)
        #expect(duration > minDuration)
        #expect(settledPosition <= settledLimit)
        #expect(laterPosition <= settledLimit)
    }

    @Test
    func bezierInversionConvergesNearFlatDerivative() {
        let cube = CubicBezierCurve(p1x: 0, p1y: 1.0 / 3, p2x: 0, p2y: 2.0 / 3)
        let nearZeroError: Double = abs(cube.value(atProgress: 0.001) - 0.1)
        let tinyProgressError: Double = abs(cube.value(atProgress: 1e-12) - 0.0001)
        let tolerance: Double = 1e-9
        #expect(nearZeroError < tolerance)
        #expect(tinyProgressError < tolerance)
        expectNoDifference(cube.value(atProgress: 0), 0)
        expectNoDifference(cube.value(atProgress: 1), 1)
    }
}
