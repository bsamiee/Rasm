internal import CoreGraphics
internal import CustomDump
internal import Fixtures
internal import Foundation
internal import SwiftUI
internal import TestSupport
internal import Testing

@testable internal import Interface

// --- [TESTS] ---------------------------------------------------------------------------

struct TransitionTests {
    @Test(arguments: Edge.allCases, [-0.05, -1, -40] as [CGFloat]) func aViewThatArrivesTooFastIsPressedAgainstTheFarSide(edge: Edge, travel: CGFloat) {
        let size = CGSize(width: 100, height: 60)
        let pressed = Rebound(edge: edge, limit: 0.25, travel: travel).effectValue(size: size)
        let (near, far) = (point(on: edge, of: size), point(on: edge.opposite, of: size))
        #expect(distance(far.applying(pressed), far) < 1e-9)
        let given = distance(near.applying(pressed), near)
        #expect(given > 0)
        #expect(given < 0.25 * distance(near, far))
    }

    @Test(arguments: Edge.allCases) func aReboundStartsItsOwnLengthOutsideItsEdge(edge: Edge) {
        let size = CGSize(width: 100, height: 60)
        let away = Rebound(edge: edge, limit: 0.25, travel: 1).effectValue(size: size)
        expectNoDifference(point(on: edge.opposite, of: size).applying(away), point(on: edge, of: size))
    }

    @MainActor @Test(arguments: [(TransitionPhase.willAppear, false), (.identity, true), (.didDisappear, false)]) func aTurnedCardIsSeenFromItsFrontAlone(phase: TransitionPhase, isSeen: Bool) throws {
        let (card, size) = (Rectangle().fill(.white).frame(width: 20, height: 20), CGSize(width: 40, height: 40))
        let drawn = try [TurnTransition.flip(), .flip(about: .horizontal), .unfold(from: .top), .unfold(from: .trailing)].map { turn in
            try Offscreen().raster(of: turn.apply(content: card, phase: phase).background(.black), size: size).values.contains { texel in texel.x > 0 }
        }
        expectNoDifference(drawn, [isSeen, isSeen, isSeen, isSeen])
    }

    private func point(on edge: Edge, of size: CGSize) -> CGPoint {
        let outward = edge.outwardNormal
        return CGPoint(x: size.width * (1 + outward.dx) / 2, y: size.height * (1 + outward.dy) / 2)
    }

    private func distance(_ first: CGPoint, _ second: CGPoint) -> CGFloat { hypot(first.x - second.x, first.y - second.y) }
}
