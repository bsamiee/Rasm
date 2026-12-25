internal import CustomDump
internal import Fixtures
internal import Interface
internal import SwiftUI
internal import TestSupport
internal import Testing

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
}
