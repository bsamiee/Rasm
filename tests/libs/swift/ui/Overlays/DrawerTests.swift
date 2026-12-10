import Foundation
import Interaction
import SwiftUI
import Testing

@testable import Overlays

// --- [OPERATIONS] ----------------------------------------------------------------------

@Test
func drawerExtentValidatesAndResolvesWithinLimit() {
    let exactPoints = DrawerExtent.points(120).resolve(in: 400) == 120
    let clampedPoints = DrawerExtent.points(500).resolve(in: 400) == 400
    let quarterFraction = DrawerExtent.fraction(0.25).resolve(in: 400) == 100
    let zeroPointsInvalid = DrawerExtent.points(0).resolve(in: 400) == nil
    let nanPointsInvalid = DrawerExtent.points(.nan).resolve(in: 400) == nil
    let overFractionInvalid = DrawerExtent.fraction(1.2).resolve(in: 400) == nil
    let zeroFractionInvalid = DrawerExtent.fraction(0).resolve(in: 400) == nil
    #expect(exactPoints)
    #expect(clampedPoints)
    #expect(quarterFraction)
    #expect(zeroPointsInvalid)
    #expect(nanPointsInvalid)
    #expect(overFractionInvalid)
    #expect(zeroFractionInvalid)
}

@Test
func drawerStopsResolvesDetentsRubberBandAndDimmingProgress() {
    let stops = DrawerStops(
        [.fraction(0.25), .fraction(0.5), .fraction(0.9)],
        selection: .fraction(0.5),
        limit: 424,
        allowsDismissal: true,
    )
    let matchesGrip = stops.gripDepth == 24
    let matchesSelected = stops.selected.extent == 224
    let matchesMinimum = stops.minimum == 124
    let matchesMaximum = stops.maximum == 384
    let fullDimming = stops.dimmingProgress(for: 384) == 1
    let zeroDimming = stops.dimmingProgress(for: 0) == 0
    #expect(stops.canResize)
    #expect(matchesGrip)
    #expect(matchesSelected)
    #expect(matchesMinimum)
    #expect(matchesMaximum)
    #expect(fullDimming)
    #expect(zeroDimming)

    let rubberBanded = stops.visibleExtent(outwardOffset: -300, canDismiss: true)
    let exceedsMaximum = rubberBanded > stops.maximum
    let dampedBelowRaw = rubberBanded < stops.maximum + 300
    #expect(exceedsMaximum)
    #expect(dampedBelowRaw)

    let nonDismissible = DrawerStops(
        [.fraction(0.25), .fraction(0.5)],
        selection: .fraction(0.25),
        limit: 424,
        allowsDismissal: false,
    )
    let clampedUndershoot = nonDismissible.visibleExtent(outwardOffset: 200, canDismiss: false)
    let staysPositive = clampedUndershoot > 0
    let belowMinimum = clampedUndershoot < nonDismissible.minimum
    #expect(staysPositive)
    #expect(belowMinimum)
}

@Test
func drawerDragResolutionSnapsOrDismissesByVelocityAndThreshold() {
    let stops = DrawerStops(
        [.points(150), .points(300)],
        selection: .points(300),
        limit: 500,
        allowsDismissal: true,
    )

    let snap = stops.resolveDragEnd(
        outwardOffset: 110,
        outwardVelocity: 120,
        canDismiss: true,
        canResize: true,
    )
    let snappedToMinimum = snap == .snap(detent: .points(150), velocity: snap.velocityValue)
    #expect(snappedToMinimum)

    let dismissByVelocity = stops.resolveDragEnd(
        outwardOffset: 140,
        outwardVelocity: 500,
        canDismiss: true,
        canResize: true,
    )
    if case .dismiss(let departure, let velocity) = dismissByVelocity {
        let positiveDeparture = departure > 0
        let positiveVelocity = velocity > 0
        #expect(positiveDeparture)
        #expect(positiveVelocity)
    } else {
        Issue.record("Expected dismiss resolution under high outward velocity")
    }

    let refusedDismiss = stops.resolveDragEnd(
        outwardOffset: 260,
        outwardVelocity: 500,
        canDismiss: false,
        canResize: true,
    )
    let clampedRefusedDismiss = refusedDismiss == .snap(detent: .points(150), velocity: refusedDismiss.velocityValue)
    #expect(clampedRefusedDismiss)
}

@Test
func drawerScrollHandoffOnlyAdmitsOutwardDragAtBoundary() {
    var handoff = DrawerScrollHandoff(isAtScrollBoundary: true)
    #expect(handoff.shouldAdmitDrawerDrag(outwardDelta: 12))
    #expect(!handoff.shouldAdmitDrawerDrag(outwardDelta: -12))

    handoff = DrawerScrollHandoff(isAtScrollBoundary: false)
    #expect(!handoff.shouldAdmitDrawerDrag(outwardDelta: 12))
}

@Test
func drawerScrollHandoffUpdatesBoundaryAcrossEdges() {
    var handoff = DrawerScrollHandoff(isAtScrollBoundary: false)

    let atTop = ScrollGeometry(
        contentOffset: CGPoint(x: 0, y: -10),
        contentSize: CGSize(width: 200, height: 600),
        contentInsets: EdgeInsets(top: 10, leading: 0, bottom: 20, trailing: 0),
        containerSize: CGSize(width: 200, height: 300),
    )
    handoff.updateScrollGeometry(atTop, edge: .bottom)
    #expect(handoff.isAtScrollBoundary)

    handoff.updateScrollGeometry(atTop, edge: .top)
    let topEdgeBlockedWhenNotAtBottom = !handoff.isAtScrollBoundary
    #expect(topEdgeBlockedWhenNotAtBottom)

    let atBottom = ScrollGeometry(
        contentOffset: CGPoint(x: 0, y: 320),
        contentSize: CGSize(width: 200, height: 600),
        contentInsets: EdgeInsets(top: 10, leading: 0, bottom: 20, trailing: 0),
        containerSize: CGSize(width: 200, height: 300),
    )
    handoff.updateScrollGeometry(atBottom, edge: .top)
    #expect(handoff.isAtScrollBoundary)

    let fittingContent = ScrollGeometry(
        contentOffset: .zero,
        contentSize: CGSize(width: 100, height: 100),
        contentInsets: EdgeInsets(),
        containerSize: CGSize(width: 200, height: 300),
    )
    handoff.updateScrollGeometry(fittingContent, edge: .leading, layoutDirection: .leftToRight)
    #expect(handoff.isAtScrollBoundary)

    let scrolledAway = ScrollGeometry(
        contentOffset: CGPoint(x: 50, y: 0),
        contentSize: CGSize(width: 500, height: 200),
        contentInsets: EdgeInsets(),
        containerSize: CGSize(width: 200, height: 200),
    )
    handoff.updateScrollGeometry(scrolledAway, edge: .trailing, layoutDirection: .leftToRight)
    let trailingBlocked = !handoff.isAtScrollBoundary
    #expect(trailingBlocked)

    handoff.updateScrollGeometry(scrolledAway, edge: .leading, layoutDirection: .rightToLeft)
    let rtlLeadingBlocked = !handoff.isAtScrollBoundary
    #expect(rtlLeadingBlocked)
}

@Test
func drawerScrollHandoffTracksWheelSequenceThroughUpdateFinishAndCancel() throws {
    let handoff = DrawerScrollHandoff()
    var sequence = WheelSequence<CGFloat>.idle

    let began = try #require(
        handoff.evaluateWheel(
            sample: WheelSample(delta: 20, isPrecise: true, phase: .began, timestamp: 1),
            sequence: sequence,
            outwardOffset: 0,
            sign: 1,
        )
    )
    sequence = began.sequence
    let beganUpdated = began.step == .update(outwardOffset: 20)
    #expect(beganUpdated)
    #expect(began.consumed)

    let changed = try #require(
        handoff.evaluateWheel(
            sample: WheelSample(delta: 35, isPrecise: true, phase: .changed, timestamp: 1.02),
            sequence: sequence,
            outwardOffset: 20,
            sign: 1,
        )
    )
    sequence = changed.sequence
    let changedUpdated = changed.step == .update(outwardOffset: 55)
    #expect(changedUpdated)

    let ended = try #require(
        handoff.evaluateWheel(
            sample: WheelSample(delta: 0, isPrecise: true, phase: .ended, timestamp: 1.04),
            sequence: sequence,
            outwardOffset: 55,
            sign: 1,
        )
    )
    let endedFinished = ended.step == .finish(outwardOffset: 55)
    let resetToIdle = ended.sequence == .idle
    #expect(endedFinished)
    #expect(resetToIdle)

    let cancelledStart = try #require(
        handoff.evaluateWheel(
            sample: WheelSample(delta: 15, isPrecise: true, phase: .began, timestamp: 2),
            sequence: .idle,
            outwardOffset: 55,
            sign: 1,
        )
    )
    let restartedFromZero = cancelledStart.step == .update(outwardOffset: 15)
    #expect(restartedFromZero)

    let cancelled = try #require(
        handoff.evaluateWheel(
            sample: WheelSample(delta: 0, isPrecise: true, phase: .cancelled, timestamp: 2.02),
            sequence: cancelledStart.sequence,
            outwardOffset: 15,
            sign: 1,
        )
    )
    let cancelledStep = cancelled.step == .cancel
    #expect(cancelledStep)
}

@Test
func drawerStopsHandlesZeroLimitAndNearestPredicateFiltering() {
    let empty = DrawerStops([.points(120), .points(240)], selection: .points(120), limit: 0, allowsDismissal: true)
    let zeroLimit = empty.limit == 0
    let zeroGrip = empty.gripDepth == 0
    let cannotResize = !empty.canResize
    #expect(zeroLimit)
    #expect(zeroGrip)
    #expect(cannotResize)

    let stops = DrawerStops(
        [.points(100), .points(200), .points(300)],
        selection: .points(200),
        limit: 424,
        allowsDismissal: true,
    )
    let nextLarger = stops.nearest(to: stops.selected.extent) { extent in extent > stops.selected.extent }
    let nextSmaller = stops.nearest(to: stops.selected.extent) { extent in extent < stops.selected.extent }
    let nothingBeyondMax = stops.nearest(to: stops.maximum) { extent in extent > stops.maximum }
    let largerIs300 = nextLarger == .points(300)
    let smallerIs100 = nextSmaller == .points(100)
    let beyondIsNil = nothingBeyondMax == nil
    #expect(largerIs300)
    #expect(smallerIs100)
    #expect(beyondIsNil)
}

extension DrawerDragResolution {
    fileprivate var velocityValue: Double {
        switch self {
            case .snap(_, let velocity), .dismiss(_, let velocity): velocity
        }
    }
}
