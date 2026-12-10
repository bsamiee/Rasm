import Foundation
import Motion
import SwiftUI
import Testing

@testable import Overlays

// --- [OPERATIONS] ----------------------------------------------------------------------

@Test
func drawerExtentValidatesAndResolvesWithinLimit() {
    #expect(DrawerExtent.points(120).resolve(in: 400) == 120)
    #expect(DrawerExtent.points(500).resolve(in: 400) == 400)
    #expect(DrawerExtent.fraction(0.25).resolve(in: 400) == 100)
    #expect(DrawerExtent.points(0).resolve(in: 400) == nil)
    #expect(DrawerExtent.points(.nan).resolve(in: 400) == nil)
    #expect(DrawerExtent.fraction(1.2).resolve(in: 400) == nil)
    #expect(DrawerExtent.fraction(0).resolve(in: 400) == nil)
}

@Test
func drawerStopsResolvesDetentsRubberBandAndDimmingProgress() {
    let stops = DrawerStops(
        [.fraction(0.25), .fraction(0.5), .fraction(0.9)],
        selection: .fraction(0.5),
        limit: 424,
        allowsDismissal: true,
    )
    #expect(stops.canResize)
    #expect(stops.gripDepth == 24)
    #expect(stops.selected.extent == 224)
    #expect(stops.minimum == 124)
    #expect(stops.maximum == 384)
    #expect(stops.dimmingProgress(for: 384) == 1)
    #expect(stops.dimmingProgress(for: 0) == 0)

    let rubberBanded = stops.visibleExtent(outwardOffset: -300, canDismiss: true)
    #expect(rubberBanded > stops.maximum)
    #expect(rubberBanded < stops.maximum + 300)

    let nonDismissible = DrawerStops(
        [.fraction(0.25), .fraction(0.5)],
        selection: .fraction(0.25),
        limit: 424,
        allowsDismissal: false,
    )
    let clampedUndershoot = nonDismissible.visibleExtent(outwardOffset: 200, canDismiss: false)
    #expect(clampedUndershoot > 0)
    #expect(clampedUndershoot < nonDismissible.minimum)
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
    #expect(snap == .snap(detent: .points(150), velocity: snap.velocityValue))

    let dismissByVelocity = stops.resolveDragEnd(
        outwardOffset: 140,
        outwardVelocity: 500,
        canDismiss: true,
        canResize: true,
    )
    if case .dismiss(let departure, let velocity) = dismissByVelocity {
        #expect(departure > 0)
        #expect(velocity > 0)
    } else {
        Issue.record("Expected dismiss resolution under high outward velocity")
    }

    let refusedDismiss = stops.resolveDragEnd(
        outwardOffset: 260,
        outwardVelocity: 500,
        canDismiss: false,
        canResize: true,
    )
    #expect(refusedDismiss == .snap(detent: .points(150), velocity: refusedDismiss.velocityValue))
}

@Test
func drawerScrollHandoffOnlyAdmitsOutwardDragAtBoundary() {
    var handoff = DrawerScrollHandoff(isAtScrollBoundary: true)
    #expect(handoff.shouldAdmitDrawerDrag(outwardDelta: 12))
    #expect(!handoff.shouldAdmitDrawerDrag(outwardDelta: -12))

    handoff = DrawerScrollHandoff(isAtScrollBoundary: false)
    #expect(!handoff.shouldAdmitDrawerDrag(outwardDelta: 12))
}

extension DrawerDragResolution {
    fileprivate var velocityValue: Double {
        switch self {
            case .snap(_, let velocity), .dismiss(_, let velocity): velocity
        }
    }
}
