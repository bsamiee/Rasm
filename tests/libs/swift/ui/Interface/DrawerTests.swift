internal import AppKit
internal import CustomDump
internal import Foundation
internal import SwiftUI
internal import Testing

@testable internal import Interface

// --- [TESTS] ---------------------------------------------------------------------------

struct DrawerTests {

    // --- [LENGTHS]

    @Test(arguments: [(Extent.points(120), CGFloat(120)), (.points(500), 400), (.fraction(0.25), 100), (.content, 260)]) func aLengthStaysWithinItsLimit(extent: Extent, expected: CGFloat) {
        expectNoDifference(extent.resolve(in: 400, content: 260), expected)
    }

    @Test(arguments: [Extent.points(0), .points(.nan), .fraction(1.2), .fraction(0), .content]) func aLengthThatMeansNothingIsRefused(extent: Extent) {
        expectNoDifference(extent.resolve(in: 400), nil)
    }

    // --- [STOPS]

    @Test(
        arguments: [
            ([.points(120), .points(240)], 424, false, 24, true), ([.points(120)], 424, true, 24, false), ([.points(120)], 424, false, 0, false), ([.points(500), .points(600)], 424, false, 0, false),
            ([.points(120), .points(240)], 0, true, 0, false)
        ] as [([Extent], CGFloat, Bool, CGFloat, Bool)]) func aDrawerHasAGripWhereItCanMove(detents: [Extent], limit: CGFloat, allowsDismissal: Bool, gripDepth: CGFloat, canResize: Bool)
    {
        let stops = DrawerStops(detents, selection: .points(120), limit: limit, allowsDismissal: allowsDismissal, gripDepth: 24)
        expectNoDifference(stops.gripDepth, gripDepth)
        expectNoDifference(stops.canResize, canResize)
    }

    @Test(arguments: [(50, false, 170...170), (-300, false, 381...519), (200, false, 21...119), (200, true, 20...20), (400, true, 0...0)] as [(CGFloat, Bool, ClosedRange<CGFloat>)])
    func aDrawerFollowsThePointerAndResistsPastItsLastStops(offset: CGFloat, canDismiss: Bool, extents: ClosedRange<CGFloat>) {
        let stops = DrawerStops([.fraction(0.25), .fraction(0.5), .fraction(0.9)], selection: .fraction(0.5), limit: 420, allowsDismissal: true, gripDepth: 20)
        let extent = stops.visibleExtent(outwardOffset: offset, canDismiss: canDismiss)
        #expect(extents.contains(extent))
    }

    @Test(arguments: [(-10, 0), (190, 0.5), (380, 1), (400, 1)] as [(CGFloat, Double)]) func theBackdropDimsWithTheDrawerUpToItsLargestStop(extent: CGFloat, progress: Double) {
        let stops = DrawerStops([.fraction(0.25), .fraction(0.9)], selection: .fraction(0.25), limit: 420, allowsDismissal: true, gripDepth: 20)
        expectNoDifference(stops.dimmingProgress(for: extent), progress)
    }

    @Test(arguments: [(.points(100), nil, .points(200)), (.points(200), .points(100), .points(300)), (.points(300), .points(200), nil)] as [(Extent, Extent?, Extent?)])
    func aStepLeadsToTheNextStopOfItsDirection(selection: Extent, smaller: Extent?, larger: Extent?) {
        let stops = DrawerStops([.points(300), .points(100), .points(200)], selection: selection, limit: 424, allowsDismissal: true)
        expectNoDifference(stops.nearest(to: stops.selected.extent) { extent in extent < stops.selected.extent }, smaller)
        expectNoDifference(stops.nearest(to: stops.selected.extent) { extent in extent > stops.selected.extent }, larger)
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

    @Test(
        arguments: [
            (110, 120, true, true, .snap(detent: .points(150), velocity: 3)), (10, 500, true, true, .snap(detent: .points(300), velocity: -50)),
            (110, 500, true, true, .dismiss(departureExtent: 214, velocity: 500.0 / 214)), (110, 500, false, true, .snap(detent: .points(150), velocity: 12.5)),
            (160, 0, true, true, .snap(detent: .points(150), velocity: 0)), (200, 0, true, true, .dismiss(departureExtent: 124, velocity: 0)),
            (110, 0, true, false, .snap(detent: .points(300), velocity: 0))
        ] as [(CGFloat, CGFloat, Bool, Bool, DrawerDragResolution)]) func aReleasedDrawerSettlesWhereItIsHeadingOrLeaves(
            offset: CGFloat, velocity: CGFloat, canDismiss: Bool, canResize: Bool, resolution: DrawerDragResolution
        )
    {
        let stops = DrawerStops([.points(150), .points(300)], selection: .points(300), limit: 500, allowsDismissal: true, gripDepth: 24)
        expectNoDifference(stops.resolveDragEnd(outwardOffset: offset, outwardVelocity: velocity, canDismiss: canDismiss, canResize: canResize), resolution)
    }

    // --- [SCROLLING]

    @Test(arguments: [(true, 12, true), (true, -12, false), (true, 0, false), (false, 12, false)] as [(Bool, CGFloat, Bool)]) func contentHandsItsDrawerOnlyAPullOutwardFromItsEnd(
        isAtEnd: Bool, delta: CGFloat, begins: Bool
    ) { expectNoDifference(DrawerScrollHandoff(isAtScrollBoundary: isAtEnd).canBeginDrawerDrag(outwardDelta: delta), begins) }

    @Test(
        arguments: [
            (.bottom, CGPoint(x: 0, y: -10), true), (.top, CGPoint(x: 0, y: -10), false), (.top, CGPoint(x: 0, y: 320), true), (.bottom, CGPoint(x: 0, y: 320), false), (.leading, .zero, true),
            (.trailing, .zero, true), (.trailing, CGPoint(x: 1, y: 0), false)
        ] as [(Edge, CGPoint, Bool)]) func aDrawerFollowsADragOnceItsContentIsAtTheEndFacingIt(edge: Edge, offset: CGPoint, isAtEnd: Bool)
    {
        let geometry = ScrollGeometry(
            contentOffset: offset, contentSize: CGSize(width: 200, height: 600), contentInsets: EdgeInsets(top: 10, leading: 0, bottom: 20, trailing: 0), containerSize: CGSize(width: 200, height: 300)
        )
        #expect(DrawerScrollHandoff(geometry, edge: edge).isAtScrollBoundary == isAtEnd)
    }

    @Test(arguments: [(Edge.trailing, LayoutDirection.leftToRight, false), (.leading, .rightToLeft, false), (.leading, .leftToRight, true), (.trailing, .rightToLeft, true)])
    func aSideDrawerReadsTheEndOfItsOwnSide(edge: Edge, direction: LayoutDirection, isAtEnd: Bool) {
        let geometry = ScrollGeometry(contentOffset: CGPoint(x: 300, y: 0), contentSize: CGSize(width: 500, height: 200), contentInsets: EdgeInsets(), containerSize: CGSize(width: 200, height: 200))
        #expect(DrawerScrollHandoff(geometry, edge: edge, layoutDirection: direction).isAtScrollBoundary == isAtEnd)
    }

    @Test(
        arguments: [
            ([(20, .began, false), (35, .changed, false), (0, .ended, false)], 1, [.update(outwardOffset: 20), .update(outwardOffset: 55), .finish(outwardOffset: 55)]),
            ([(-20, .began, false), (-35, .changed, false), (0, .ended, false)], -1, [.update(outwardOffset: 20), .update(outwardOffset: 55), .finish(outwardOffset: 55)]),
            ([(20, .began, false), (0, .ended, false), (30, .began, true)], 1, [.update(outwardOffset: 20), .finish(outwardOffset: 20), nil]),
            ([(15, .began, false), (0, .cancelled, false)], 1, [.update(outwardOffset: 15), .cancel]), ([(40, [], false)], 1, [.finish(outwardOffset: 40)]),
            ([(20, .began, false), (40, [], false), (35, .changed, false), (0, .ended, false)], 1, [.update(outwardOffset: 20), nil, .update(outwardOffset: 55), .finish(outwardOffset: 55)])
        ] as [([(CGFloat, NSEvent.Phase, Bool)], CGFloat, [DrawerScrollHandoff.WheelStep?])]) func aScrollMovesTheDrawerUntilTheFingersLift(
            scrolls: [(CGFloat, NSEvent.Phase, Bool)], sign: CGFloat, steps: [DrawerScrollHandoff.WheelStep?]
        )
    {
        var sequence = WheelSequence<CGFloat>.idle
        let taken = scrolls.enumerated().map { index, scroll in
            let sample = WheelSample(delta: scroll.0, isPrecise: true, phase: scroll.1, isMomentum: scroll.2, timestamp: .seconds(Double(index) / 60))
            let next = DrawerScrollHandoff().evaluateWheel(sample: sample, sequence: sequence, outwardOffset: sequence.pendingPosition ?? 0, sign: sign)
            sequence = next?.sequence ?? sequence
            return next?.step
        }
        expectNoDifference(taken, steps)
    }
}
