internal import CustomDump
internal import Fixtures
internal import SwiftUI
internal import TestSupport
internal import Testing

@testable internal import Interface

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Raster { fileprivate var mirrored: Self { Self(width: width, height: height) { x, y in self[width - 1 - x, y] } } }

// --- [TESTS] ---------------------------------------------------------------------------

@MainActor struct RightToLeftTests {
    @Test(arguments: [Edge.leading, .trailing], [TransitionPhase.willAppear, .didDisappear]) func aSlideTowardAnEdgeIsMirroredOnce(edge: Edge, phase: TransitionPhase) throws {
        let mark = SlideTransition.slide(toward: edge, distance: 20).apply(content: Rectangle().fill(.red).frame(width: 10, height: 10), phase: phase)
        let size = CGSize(width: 80, height: 10)
        let leftToRight = try Offscreen().raster(of: mark, size: size)
        let rightToLeft = try Offscreen(layoutDirection: .rightToLeft).raster(of: mark, size: size)
        #expect(leftToRight != leftToRight.mirrored)
        #expect(rightToLeft == leftToRight.mirrored)
    }

    @Test(arguments: [0, 0.25, 1]) func aMarqueeAndARunningMeterTravelTheOtherWay(progress: Double) throws {
        let size = CGSize(width: 80, height: 10)
        let marquee = MarqueeRow(content: Rectangle().fill(.red).frame(width: 10, height: 10), gap: 20, distance: 30, travelled: progress)
        let meter = IndeterminateMark(form: .rule, edge: .leading, tint: AnyShapeStyle(.red), size: size, scale: 0.25, phase: 0.25 + progress / 2)
        try [AnyView(marquee), AnyView(meter)].forEach { mark in
            let row = mark.frame(maxWidth: .infinity, alignment: .leading)
            let leftToRight = try Offscreen().raster(of: row, size: size)
            #expect(leftToRight != leftToRight.mirrored)
            #expect(try Offscreen(layoutDirection: .rightToLeft).raster(of: row, size: size) == leftToRight.mirrored)
        }
    }

    @Test(arguments: [LayoutDirection.leftToRight, .rightToLeft]) func theSecondOfFourRadialItemsStandsOnTheTrailingSide(direction: LayoutDirection) throws {
        let item = RadialMenuItem(id: 1, title: "", systemImage: "circle.fill")
        let stage = Offscreen(layoutDirection: direction)
        let drawn = try stage.raster(of: RadialMenu(items: [nil, item, nil, nil]) { _, _ in })
        let empty = try stage.raster(of: RadialMenu<Int>(items: [nil, nil, nil, nil]) { _, _ in })
        let columns = drawn.values.indices.filter { drawn.values[$0] != empty.values[$0] }.map { $0 % drawn.width }
        let (first, last) = try (#require(columns.min()), #require(columns.max()))
        #expect((first < drawn.width / 2, last < drawn.width / 2) == (direction == .rightToLeft, direction == .rightToLeft), "\(first) to \(last) of \(drawn.width)")
    }
}
