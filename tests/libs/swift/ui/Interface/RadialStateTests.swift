internal import CoreGraphics
internal import CustomDump
internal import Foundation
internal import Interface
internal import Testing

// --- [TESTS] ---------------------------------------------------------------------------

struct RadialStateTests {
    @Test func tracksRingsAndClampsOriginInsideBounds() {
        let bounds = CGRect(x: 0, y: 0, width: 1000, height: 800)
        let clamped = RadialMetrics.standard.origin(for: CGPoint(x: 10, y: 10), in: bounds)
        expectNoDifference(clamped, CGPoint(x: 110, y: 110))

        let initial = RadialState(origin: CGPoint(x: 500, y: 400), slotCount: 8)
        let center = initial.moving(to: CGPoint(x: 505, y: 405))
        expectNoDifference(center.outcome, .center)

        let east = center.state.moving(to: CGPoint(x: 550, y: 400))
        expectNoDifference(east.outcome, .slot(index: 2, ring: 0))

        let ring1 = east.state.moving(to: CGPoint(x: 590, y: 400))
        expectNoDifference(ring1.outcome, .slot(index: 2, ring: 1))

        let inward = ring1.state.moving(to: CGPoint(x: 550, y: 400))
        expectNoDifference(inward.outcome, .resumeCurrent)
    }

    @Test func clampedRadialOriginTracksDisplacementFromPhysicalTriggerAndContinuesAtEdge() {
        let origin = CGPoint(x: 110, y: 110)
        let initial = RadialState(origin: origin, slotCount: 8, pointer: CGPoint(x: 10, y: 10))
        let small = initial.moving(to: CGPoint(x: 20, y: 10))
        expectNoDifference(small.outcome, .center)
        expectNoDifference(small.state.virtualPointer, CGPoint(x: 120, y: 110))

        let edgeMovement = small.state.moving(to: CGPoint(x: 20, y: 10), by: CGVector(dx: 60, dy: 0))
        expectNoDifference(edgeMovement.outcome, .slot(index: 2, ring: 0))
        expectNoDifference(edgeMovement.state.virtualPointer, CGPoint(x: 180, y: 110))
        expectNoDifference(edgeMovement.state.accumulatedDelta, CGVector(dx: 70, dy: 0))
    }

    @Test func radialOddSlotReversalsUseAnglesRatherThanSlotIndexDistance() {
        let start = RadialState(origin: .zero, slotCount: 5)
        let outer = start.moving(to: CGPoint(x: 0, y: -120))

        let inward = outer.state.moving(to: CGPoint(x: 40, y: 30))
        expectNoDifference(inward.outcome, .resumeCurrent)
        expectNoDifference(inward.state.currentSlot, 0)
        expectNoDifference(inward.state.ringIndex, 1)

        let throughOrigin = outer.state.moving(to: CGPoint(x: -1, y: 50))
        expectNoDifference(throughOrigin.outcome, .slot(index: 3, ring: 0))
    }

    @Test func radialCommitAndCancelThresholdsAreIndependent() {
        let metrics = RadialMetrics(commitRadius: 40, cancelRadius: 10)
        let start = RadialState(origin: .zero)
        let center = start.moving(to: CGPoint(x: 25, y: 0), metrics: metrics)
        expectNoDifference(center.outcome, .center)
        let committed = center.state.moving(to: CGPoint(x: 45, y: 0), metrics: metrics)
        expectNoDifference(committed.outcome, .slot(index: 2, ring: 0))
        let retained = committed.state.moving(to: CGPoint(x: 25, y: 0), metrics: metrics)
        expectNoDifference(retained.outcome, .resumeCurrent)
        let cancelled = retained.state.moving(to: CGPoint(x: 5, y: 0), metrics: metrics)
        expectNoDifference(cancelled.outcome, .cancelled)
        expectNoDifference(cancelled.state.moving(to: .zero, metrics: metrics).outcome, .cancelled)
    }

    @Test func metricsStoredInPartTakeTheDefaultsForTheRest() throws {
        expectNoDifference(try JSONDecoder().decode(RadialMetrics.self, from: Data(#"{"outerRadius":140}"#.utf8)), RadialMetrics(outerRadius: 140))
    }

    @Test(
        arguments: [
            (180, 90, false, 90), (180, 270, false, 270), (270, 90, false, 180), (0, 0, false, 0), (90, 0, false, 45), (90, 270, true, nil), (180, 0, true, nil), (nil, 270, true, 270),
            (nil, 180, false, 180)
        ] as [(Double?, Double, Bool, Double?)]) func anArrowMovesTheSelectionToWhereItPoints(from: Double?, heading: Double, hasCenter: Bool, to: Double?)
    {
        let state = RadialState(origin: .zero, slotCount: 8, currentSlot: from.map { Int($0 / 45) })
        let steps = sequence(first: state) { $0.stepping(toward: heading, hasCenter: hasCenter, eligibleSlots: [0, 1, 2, 4, 6]) }
        expectNoDifference(steps.dropFirst().first { _ in true }?.currentSlot.map { Double($0) * 45 }, to)
    }

    @Test func anArrowComesToRestBetweenTwoSlotsAtOneDistance() {
        let steps = sequence(first: RadialState(origin: .zero, slotCount: 7, currentSlot: 3)) { $0.stepping(toward: 180) }
        expectNoDifference(steps.prefix(4).map(\.currentSlot), [3, 3, 3, 3])
    }
}
