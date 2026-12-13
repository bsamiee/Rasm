internal import CoreGraphics
internal import CustomDump
internal import Desktop
internal import Foundation
import Interface
internal import Testing

// --- [OPERATIONS] ----------------------------------------------------------------------

@Suite struct RadialAndSwitcherRegressionTests {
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

    @Test func legacyRadialMetricsJSONRetainsItsFieldContract() throws {
        let metricsJSON = """
            {"outerRadius":110,"innerRadius":34,"deadzoneRadius":18,"cardinalBiasDegrees":6,"swipeStepThreshold":40,"antiSpinCutoffDegrees":179,"ringStepWidth":44}
            """
        let metrics = try JSONDecoder().decode(RadialMetrics.self, from: Data(metricsJSON.utf8))
        expectNoDifference(metrics.commitRadius, 34)
        expectNoDifference(metrics.cancelRadius, 18)
        expectNoDifference(metrics.originCrossingDegrees, 150)
        expectNoDifference(metrics, .standard)
    }
}
