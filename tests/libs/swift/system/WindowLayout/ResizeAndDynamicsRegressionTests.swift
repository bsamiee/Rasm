internal import CoreGraphics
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
        #expect(resized[2] == CGRect(x: 364, y: 0, width: 240, height: 250))
        #expect(resized[3] == CGRect(x: 0, y: 293, width: 300, height: 260))
        #expect(resized[4] == CGRect(x: 364, y: 293, width: 240, height: 260))
        #expect(resized[5] == frames[5])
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
        #expect(resized[1] == CGRect(x: 125, y: 94, width: 415, height: 406))
        #expect(resized[2] == CGRect(x: 0, y: 0, width: 120, height: 90))
        #expect(resized[3] == CGRect(x: 0, y: 180, width: 120, height: 320))
        #expect(resized[4] == CGRect(x: 545, y: 180, width: 120, height: 320))
        #expect(resized[5] == CGRect(x: 545, y: 180, width: 255, height: 320))
    }

    @Test(arguments: [0.35, 1.0, 2.5])
    func oscillatorReportsTheDerivativeOfItsPosition(dampingRatio: Double) {
        let spring = SpringOscillator(value: 15, target: 70, velocity: -28, response: 0.8, dampingRatio: dampingRatio)
        let time = 0.25
        let step = 1e-5
        let derivative = (spring.position(at: time + step) - spring.position(at: time - step)) / (2 * step)
        #expect(spring.position(at: 0) == 15)
        #expect(abs(spring.velocity(at: 0) + 28) < 1e-9)
        #expect(abs(spring.velocity(at: time) - derivative) < 1e-4)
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
        #expect(spring.angularFrequency == 2 * Double.pi / 0.7)
        #expect(spring.dampingRatio == 0.4)
        #expect(spring.settlingDuration() == 0)
        #expect(spring.offsetBy(12).settlingDuration() == 0)
        let curve = DecelerationCurve(initialValue: 40, initialVelocity: 300, policy: policy)
        #expect(abs(curve.velocity(at: 0.001) - 298.5) < 1e-9)
        let tracker = SwipeVelocityTracker(policy: policy)
            .recording(position: 3, at: 0)
            .recording(position: 27, at: 0.12)
        #expect(abs(tracker.estimatedVelocity - 200) < 1e-6)
        #expect(StripOverscroll.rubberBand(offset: 200, within: 0...100, policy: policy) == 130)
        #expect(StripOverscroll.rubberBand(offset: -100, within: 0...100, policy: policy) == -30)
        #expect(StripOverscroll.rubberBand(offset: 70, within: 0...100, policy: policy) == 70)
    }

    @Test
    func verySlowOverdampedSpringRemainsSettledAfterReturnedDuration() {
        let spring = SpringOscillator(value: 4000, target: 0, response: 1, dampingRatio: 25)
        let duration = spring.settlingDuration(threshold: 0.25)
        #expect(duration.isFinite && duration > 8)
        #expect(abs(spring.position(at: duration)) <= 0.25)
        #expect(abs(spring.position(at: duration + 10)) <= 0.25)
    }

    @Test
    func bezierInversionConvergesNearFlatDerivative() {
        let cube = CubicBezierCurve(p1x: 0, p1y: 1.0 / 3, p2x: 0, p2y: 2.0 / 3)
        #expect(abs(cube.value(atProgress: 0.001) - 0.1) < 1e-9)
        #expect(abs(cube.value(atProgress: 1e-12) - 0.0001) < 1e-9)
        #expect(cube.value(atProgress: 0) == 0)
        #expect(cube.value(atProgress: 1) == 1)
    }
}
