internal import CoreGraphics
internal import CustomDump
internal import Desktop
internal import Interface
internal import PropertyBased
internal import SwiftUI
internal import Testing

// --- [TESTS] ---------------------------------------------------------------------------

struct ResizeAndDynamicsTests {

    // --- [RESIZING]

    @Test func windowsMeetingAtACornerFollowItAndKeepTheirGaps() {
        let frames = [
            1: CGRect(x: 0, y: 0, width: 300, height: 250), 2: CGRect(x: 304, y: 0, width: 300, height: 250), 3: CGRect(x: 0, y: 253, width: 300, height: 300),
            4: CGRect(x: 304, y: 253, width: 300, height: 300), 5: CGRect(x: 650, y: 253, width: 150, height: 300)
        ]
        let resized = frames.resizingCooperatively(1, to: CGRect(x: 0, y: 0, width: 360, height: 290), in: CGRect(x: 0, y: 0, width: 800, height: 553), tolerance: CGSize(width: 4, height: 3))
        let expected = [
            1: CGRect(x: 0, y: 0, width: 360, height: 290), 2: CGRect(x: 364, y: 0, width: 240, height: 290), 3: CGRect(x: 0, y: 293, width: 360, height: 260),
            4: CGRect(x: 364, y: 293, width: 240, height: 260), 5: CGRect(x: 650, y: 253, width: 150, height: 300)
        ]
        expectNoDifference(resized, expected)
    }

    @Test func aGridHasNoHoleAndNoOverlapHoweverOneOfItsTilesIsResized() async {
        let bounds = CGRect(x: 0, y: 0, width: 1_200, height: 900)
        let side = 3
        let cell = CGSize(width: bounds.width / CGFloat(side), height: bounds.height / CGFloat(side))
        let cells = (0..<(side * side)).map { index in CGRect(x: CGFloat(index % side) * cell.width, y: CGFloat(index / side) * cell.height, width: cell.width, height: cell.height) }
        let grid = Dictionary(uniqueKeysWithValues: zip(cells.indices, cells))
        await propertyCheck(
            input: Gen.int(in: 0...(cells.count - 1)), Gen.int(in: -300...300), Gen.int(in: -200...200),
            perform: { tile, dx, dy in
                let frame = cells[tile]
                let (last, lowest) = (frame.maxX == bounds.maxX, frame.maxY == bounds.maxY)
                let proposed = CGRect(
                    x: frame.minX + (last ? CGFloat(dx) : 0), y: frame.minY + (lowest ? CGFloat(dy) : 0), width: frame.width + CGFloat(last ? -dx : dx),
                    height: frame.height + CGFloat(lowest ? -dy : dy))
                let tiles = Array(
                    grid.resizingCooperatively(tile, to: proposed, in: bounds, minimumSize: { _ in CGSize(width: 100, height: 100) }, moving: [last ? .left : .right, lowest ? .up : .down]).values)
                expectNoDifference(tiles.totalArea, bounds.width * bounds.height)
                expectNoDifference(tiles.overlaps { shared in shared.width > 1e-6 && shared.height > 1e-6 }, [])
            }, sourceLocation: #Testing::sourceLocation)
    }

    @Test func narrowestSiblingClampsAnchorWithoutMovingOppositeEdges() {
        let frames = [
            1: CGRect(x: 200, y: 180, width: 300, height: 320), 2: CGRect(x: 0, y: 0, width: 195, height: 176), 3: CGRect(x: 0, y: 180, width: 195, height: 320),
            4: CGRect(x: 505, y: 180, width: 160, height: 320), 5: CGRect(x: 505, y: 180, width: 295, height: 320)
        ]
        let resized = frames.resizingCooperatively(
            1, to: CGRect(x: 20, y: 30, width: 680, height: 470), in: CGRect(x: 0, y: 0, width: 800, height: 600), tolerance: CGSize(width: 5, height: 4),
            minimumSize: { _ in CGSize(width: 120, height: 90) })
        expectNoDifference(resized[1], CGRect(x: 125, y: 94, width: 415, height: 406))
        expectNoDifference(resized[2], CGRect(x: 0, y: 0, width: 120, height: 90))
        expectNoDifference(resized[3], CGRect(x: 0, y: 94, width: 120, height: 406))
        expectNoDifference(resized[4], CGRect(x: 545, y: 180, width: 120, height: 320))
        expectNoDifference(resized[5], CGRect(x: 545, y: 180, width: 255, height: 320))
    }

    // --- [DYNAMICS]

    @Test(arguments: [0.35, 1.0, 2.5, 25.0]) func springReportsTheDerivativeOfItsDisplacement(dampingRatio: Double) {
        let spring = StripDynamicsPolicy(response: 0.8, dampingRatio: dampingRatio).spring
        let state = { (time: Double) -> (position: Double, velocity: Double) in spring.motionSample(from: -55, to: 0, velocity: -28, at: time) }
        let time = 0.25
        let step = 1e-5
        let (earlier, later): (Double, Double) = (state(time - step).position, state(time + step).position)
        let derivative: Double = (later - earlier) / (2 * step)
        let derivativeError: Double = abs(state(time).velocity - derivative)
        let start = state(0)
        expectNoDifference([start.position, start.velocity], [-55, -28])
        #expect(derivativeError < 1e-4)
    }

    @Test func customPolicyControlsAllFourStripDynamics() {
        let policy = StripDynamicsPolicy(
            response: 0.7, dampingRatio: 0.4, settlingThreshold: 3, decelerationRate: 0.995, velocity: .window(.milliseconds(200)), rubberBand: RubberBand(resistance: 0.6, limit: 60))
        let velocityError: Double = abs(policy.deceleration.velocity(300, at: 0.001) - 298.5)
        #expect(velocityError < 1e-9)
        let tracker = VelocityEstimator<Double>(policy.velocity).recording(value: 3, at: .zero)
        let released = Double(tracker.rate(releasedAt: 27, time: .milliseconds(120)) ?? 0)
        #expect(abs(released - 200) < 1e-6)
        expectNoDifference(tracker.rate(releasedAt: 27, time: .milliseconds(300)), nil)
        expectNoDifference([200, -100, 70].map { offset in policy.rubberBand.clampedOffset(offset, within: 0...100, dimension: 1000) }, [130, -30, 70])
    }

    @Test(arguments: [(0.35, 1.0, -400.0), (0.8, 0.35, 900.0), (1.0, 25.0, 4000.0)]) func springsStaySettledAfterTheirSettlingDuration(response: Double, dampingRatio: Double, distance: Double) {
        let dynamics = StripDynamicsPolicy(response: response, dampingRatio: dampingRatio)
        let duration = dynamics.spring.settlingDuration(fromValue: distance, toValue: 0, initialVelocity: 0, epsilon: dynamics.settlingThreshold)
        let distances = (0...100).map { (step: Int) -> Double in
            let time: Double = duration * (1 + Double(step) / 100)
            return abs(dynamics.spring.motionSample(from: distance, to: 0, velocity: 0, at: time).position)
        }
        #expect(duration.isFinite)
        #expect(distances.allSatisfy { remaining in remaining <= dynamics.settlingThreshold })
    }

    @Test func decelerationArrivalCoversNegativeTravelZeroAndUnreachableTargets() throws {
        let curve = DecelerationCurve(rate: 0.998)
        let halfLimit: Double = -curve.displacement(-1_000, at: .infinity) / 2
        let negative = try #require(curve.arrival(at: -halfLimit, initialVelocity: -1_000))
        let travelled: Double = curve.displacement(-1_000, at: negative.time)
        #expect(abs(travelled + halfLimit) < 1e-6)
        #expect(abs(negative.velocity + 500) < 1e-6)
        let zero = try #require(curve.arrival(at: 0, initialVelocity: 400))
        expectNoDifference([zero.time, zero.velocity], [0, 400])
        #expect(curve.arrival(at: 10, initialVelocity: 0) == nil)
        #expect(curve.arrival(at: 10, initialVelocity: -400) == nil)
        #expect(curve.arrival(at: curve.displacement(400, at: .infinity), initialVelocity: 400) == nil)
    }
}
