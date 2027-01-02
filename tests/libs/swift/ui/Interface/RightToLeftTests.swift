internal import Algorithms
internal import CustomDump
internal import Fixtures
internal import SwiftUI
internal import TestSupport
internal import Testing

@testable internal import Interface

// --- [FIXTURES] ------------------------------------------------------------------------

@MainActor private func expectMirrored(_ mark: some View, size: CGSize, sourceLocation: SourceLocation = #Testing::sourceLocation) throws {
    let original = try Offscreen().raster(of: mark, size: size)
    let mirrored = Raster(width: original.width, height: original.height) { x, y in original[original.width - 1 - x, y] }
    #expect(original != mirrored, sourceLocation: sourceLocation)
    try Offscreen(layoutDirection: .rightToLeft).raster(of: mark, size: size).expect(matches: mirrored, sourceLocation: sourceLocation)
}

// --- [TESTS] ---------------------------------------------------------------------------

@MainActor struct RightToLeftTests {
    private let size = CGSize(width: 80, height: 10)

    @Test(arguments: [Edge.leading, .trailing], [TransitionPhase.willAppear, .didDisappear]) func aSlideTowardAnEdgeIsMirroredOnce(edge: Edge, phase: TransitionPhase) throws {
        let mark = SlideTransition.slide(toward: edge, distance: 20).apply(content: Rectangle().fill(.red).frame(width: 10, height: 10), phase: phase)
        try expectMirrored(mark, size: size)
    }

    @Test(arguments: [0, 0.25, 1]) func aMarqueeAndARunningMeterTravelTheOtherWay(progress: Double) throws {
        let marquee = MarqueeRow(content: Rectangle().fill(.red).frame(width: 10, height: 10), gap: 20, distance: 30, travelled: progress)
        let meter = IndeterminateMark(options: MeterOptions(.rule), tint: AnyShapeStyle(.red), size: size, scale: 0.25, phase: 0.25 + progress / 2)
        try expectMirrored(marquee.frame(maxWidth: .infinity, alignment: .leading), size: size)
        try expectMirrored(meter.frame(maxWidth: .infinity, alignment: .leading), size: size)
    }

    @Test(
        arguments: [
            (.mirrors, .rightToLeft, true), (.mirrors, .leftToRight, false), (.fixed, .rightToLeft, false), (.mirrors(in: .leftToRight), .leftToRight, true),
            (.mirrors(in: .leftToRight), .rightToLeft, false)
        ] as [(LayoutDirectionBehavior, LayoutDirection, Bool)]) func aPathReadsWhereItsShapeIsDrawn(behavior: LayoutDirectionBehavior, direction: LayoutDirection, isMirrored: Bool)
    {
        let transform = behavior.transform(in: CGRect(x: 40, y: 0, width: 100, height: 20), for: direction)
        let strip = Path(CGRect(x: 40, y: 0, width: 20, height: 20)).applying(transform)
        expectNoDifference([strip.contains(CGPoint(x: 50, y: 10)), strip.contains(CGPoint(x: 130, y: 10))], [!isMirrored, isMirrored])
    }

    @Test(arguments: [LayoutDirection.leftToRight, .rightToLeft]) func theSecondOfFourRadialItemsStandsOnTheTrailingSide(direction: LayoutDirection) throws {
        let stage = Offscreen(layoutDirection: direction)
        func render(_ second: RadialItem<Int>?) throws -> Raster<SIMD4<UInt8>> {
            let menu = RadialMenu(items: [nil, second, nil, nil], label: { _ in RadialMenuLabel(Text(verbatim: ""), icon: .symbol(.system("circle.fill"))) }, onSelect: { _, _ in })
            return try stage.raster(of: stage.host(menu))
        }
        let empty = try render(nil)
        let drawn = try render(RadialItem(1)).snapped(to: empty, within: 64)
        let changed = drawn.values.indices.filter { drawn.values[$0] != empty.values[$0] }
        let columns = changed.map { $0 % drawn.width }
        let ends = try #require(columns.minAndMax())
        #expect([ends.min, ends.max].allSatisfy { ($0 < drawn.width / 2) == (direction == .rightToLeft) }, "\(ends) of \(drawn.width)")
    }
}
