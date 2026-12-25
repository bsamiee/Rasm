internal import AppKit
internal import CustomDump
internal import Foundation
internal import SwiftUI
internal import Testing

@testable import Interface

// --- [TESTS] ---------------------------------------------------------------------------

@Test(arguments: [(Extent.points(120), CGFloat(120)), (.points(500), 400), (.fraction(0.25), 100), (.content, 260)]) func aLengthStaysWithinItsLimit(extent: Extent, expected: CGFloat) {
    expectNoDifference(extent.resolve(in: 400, content: 260), expected)
}

@Test(arguments: [Extent.points(0), .points(.nan), .fraction(1.2), .fraction(0), .content]) func aLengthThatMeansNothingIsRefused(extent: Extent) { expectNoDifference(extent.resolve(in: 400), nil) }

@Test func drawerStopsResolvesDetentsRubberBandAndDimmingProgress() {
    let stops = DrawerStops([.fraction(0.25), .fraction(0.5), .fraction(0.9)], selection: .fraction(0.5), limit: 420, allowsDismissal: true, gripDepth: 20)
    #expect(stops.canResize)
    expectNoDifference(stops.selected.extent, 220)
    expectNoDifference(stops.minimum, 120)
    expectNoDifference(stops.maximum, 380)
    expectNoDifference(stops.dimmingProgress(for: 400), 1)
    expectNoDifference(stops.dimmingProgress(for: -10), 0)

    let rubberBanded = stops.visibleExtent(outwardOffset: -300, canDismiss: true)
    #expect(rubberBanded > stops.maximum)
    #expect(rubberBanded < stops.maximum + 300)

    let nonDismissible = DrawerStops([.fraction(0.25), .fraction(0.5)], selection: .fraction(0.25), limit: 424, allowsDismissal: false)
    let clampedUndershoot = nonDismissible.visibleExtent(outwardOffset: 200, canDismiss: false)
    #expect(clampedUndershoot > 0)
    #expect(clampedUndershoot < nonDismissible.minimum)
}

@Test func drawerDragResolutionSnapsOrDismissesByVelocityAndThreshold() {
    let stops = DrawerStops([.points(150), .points(300)], selection: .points(300), limit: 500, allowsDismissal: true, gripDepth: 24)

    let snap = stops.resolveDragEnd(outwardOffset: 110, outwardVelocity: 120, canDismiss: true, canResize: true)
    expectNoDifference(snap, .snap(detent: .points(150), velocity: 3))

    let dismissByVelocity = stops.resolveDragEnd(outwardOffset: 140, outwardVelocity: 500, canDismiss: true, canResize: true)
    expectNoDifference(dismissByVelocity, .dismiss(departureExtent: 184, velocity: 500.0 / 184.0))

    let refusedDismiss = stops.resolveDragEnd(outwardOffset: 260, outwardVelocity: 500, canDismiss: false, canResize: true)
    switch refusedDismiss {
    case .snap(let detent, let velocity):
        expectNoDifference(detent, .points(150))
        #expect(velocity < 0)
    case .dismiss: Issue.record("Expected snap when dismissal is unavailable")
    }
}

@Test func drawerStopsHandlesZeroLimitAndNearestPredicateFiltering() {
    let empty = DrawerStops([.points(120), .points(240)], selection: .points(120), limit: 0, allowsDismissal: true)
    expectNoDifference(empty.limit, 0)
    expectNoDifference(empty.gripDepth, 0)
    #expect(!empty.canResize)

    let stops = DrawerStops([.points(100), .points(200), .points(300)], selection: .points(200), limit: 424, allowsDismissal: true)
    let nextLarger = stops.nearest(to: stops.selected.extent) { extent in extent > stops.selected.extent }
    let nextSmaller = stops.nearest(to: stops.selected.extent) { extent in extent < stops.selected.extent }
    let nothingBeyondMax = stops.nearest(to: stops.maximum) { extent in extent > stops.maximum }
    expectNoDifference(nextLarger, .points(300))
    expectNoDifference(nextSmaller, .points(100))
    expectNoDifference(nothingBeyondMax, nil)
}

@Test func drawerScrollHandoffOnlyBeginsOutwardDragAtBoundary() {
    var handoff = DrawerScrollHandoff(isAtScrollBoundary: true)
    #expect(handoff.canBeginDrawerDrag(outwardDelta: 12))
    #expect(!handoff.canBeginDrawerDrag(outwardDelta: -12))

    handoff = DrawerScrollHandoff(isAtScrollBoundary: false)
    #expect(!handoff.canBeginDrawerDrag(outwardDelta: 12))
}

@Test(
    arguments: [
        (.bottom, CGPoint(x: 0, y: -10), true), (.top, CGPoint(x: 0, y: -10), false), (.top, CGPoint(x: 0, y: 320), true), (.bottom, CGPoint(x: 0, y: 320), false), (.leading, .zero, true),
        (.trailing, .zero, true), (.trailing, CGPoint(x: 1, y: 0), false)
    ] as [(Edge, CGPoint, Bool)]) func aDrawerFollowsADragOnceItsContentIsAtTheEndFacingIt(edge: Edge, offset: CGPoint, isAtEnd: Bool)
{
    let geometry = ScrollGeometry(
        contentOffset: offset, contentSize: CGSize(width: 200, height: 600), contentInsets: EdgeInsets(top: 10, leading: 0, bottom: 20, trailing: 0), containerSize: CGSize(width: 200, height: 300))
    #expect(DrawerScrollHandoff(geometry, edge: edge).isAtScrollBoundary == isAtEnd)
}

@Test(arguments: [(Edge.trailing, LayoutDirection.leftToRight, false), (.leading, .rightToLeft, false), (.leading, .leftToRight, true), (.trailing, .rightToLeft, true)])
func aSideDrawerReadsTheEndOfItsOwnSide(edge: Edge, direction: LayoutDirection, isAtEnd: Bool) {
    let geometry = ScrollGeometry(contentOffset: CGPoint(x: 300, y: 0), contentSize: CGSize(width: 500, height: 200), contentInsets: EdgeInsets(), containerSize: CGSize(width: 200, height: 200))
    #expect(DrawerScrollHandoff(geometry, edge: edge, layoutDirection: direction).isAtScrollBoundary == isAtEnd)
}

@Test(arguments: [(CGFloat?.some(90), CGFloat(110), CGFloat(110)), (900, 420, 380), (nil, 380, 380)]) func aDrawerStopsWhereItsContentEnds(content: CGFloat?, selected: CGFloat, minimum: CGFloat) {
    let stops = DrawerStops([.content, .fraction(0.9)], selection: .content, limit: 420, content: content, allowsDismissal: true, gripDepth: 20)
    expectNoDifference([stops.selected.extent, stops.minimum], [selected, minimum])
}

@Test func aDrawerThatStandsStillKeepsItsMeasureWhileItsContentGrows() {
    let stops = DrawerStops([.content], selection: .content, limit: 420, content: 90, allowsDismissal: false, gripDepth: 20)
    expectNoDifference([stops.resolved(in: 420, content: 200), stops.resolved(in: 500, content: 200)].map(\.selected.extent), [90, 200])
}

@Test(arguments: [(CGFloat(0), CGFloat(120)), (120, 120), (120.4, 120), (121, 220), (300, 380), (460, 380)]) func contentKeepsTheLengthOfTheStopThatCoversIt(extent: CGFloat, settled: CGFloat) {
    let stops = DrawerStops([.fraction(0.25), .fraction(0.5), .fraction(0.9)], selection: .fraction(0.5), limit: 420, allowsDismissal: true, gripDepth: 20)
    expectNoDifference(stops.settledExtent(covering: extent), settled)
}

@Test func drawerScrollHandoffTracksWheelSequenceThroughUpdateFinishAndCancel() throws {
    let handoff = DrawerScrollHandoff()
    var sequence = WheelSequence<CGFloat>.idle

    let began = try #require(handoff.evaluateWheel(sample: WheelSample(delta: 20, isPrecise: true, phase: .began, timestamp: 1), sequence: sequence, outwardOffset: 0, sign: 1))
    sequence = began.sequence
    #expect(began.step == .update(outwardOffset: 20))
    #expect(began.consumed)

    let changed = try #require(handoff.evaluateWheel(sample: WheelSample(delta: 35, isPrecise: true, phase: .changed, timestamp: 1.02), sequence: sequence, outwardOffset: 20, sign: 1))
    sequence = changed.sequence
    #expect(changed.step == .update(outwardOffset: 55))

    let ended = try #require(handoff.evaluateWheel(sample: WheelSample(delta: 0, isPrecise: true, phase: .ended, timestamp: 1.04), sequence: sequence, outwardOffset: 55, sign: 1))
    expectNoDifference(ended.step, .finish(outwardOffset: 55))
    expectNoDifference(ended.sequence, .idle)

    let cancelledStart = try #require(handoff.evaluateWheel(sample: WheelSample(delta: 15, isPrecise: true, phase: .began, timestamp: 2), sequence: .idle, outwardOffset: 55, sign: 1))
    #expect(cancelledStart.step == .update(outwardOffset: 15))

    let cancelled = try #require(
        handoff.evaluateWheel(sample: WheelSample(delta: 0, isPrecise: true, phase: .cancelled, timestamp: 2.02), sequence: cancelledStart.sequence, outwardOffset: 15, sign: 1))
    expectNoDifference(cancelled.step, .cancel)
}
