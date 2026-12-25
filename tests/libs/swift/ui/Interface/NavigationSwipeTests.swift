internal import CoreFoundation
internal import CustomDump
internal import SwiftUI
internal import Testing

@testable internal import Interface

// --- [TESTS] ---------------------------------------------------------------------------

struct NavigationSwipeTests {
    @Test(arguments: [
        (CGVector(dx: 6, dy: 1), LayoutDirection.leftToRight, NavigationDirection?.some(.back)), (CGVector(dx: -6, dy: 1), .leftToRight, .forward), (CGVector(dx: 6, dy: 1), .rightToLeft, .forward),
        (CGVector(dx: -6, dy: 1), .rightToLeft, .back), (CGVector(dx: 2, dy: 6), .leftToRight, nil), (.zero, .leftToRight, nil)
    ]) func aSwipeGoesTheWayThePageMoves(delta: CGVector, layoutDirection: LayoutDirection, direction: NavigationDirection?) {
        #expect(NavigationSwipe.starting(delta, over: 200, layoutDirection: layoutDirection, canStep: { _ in true })?.direction == direction)
    }

    @Test func aSwipeTowardNoPageIsLeftToTheContent() { #expect(NavigationSwipe.starting(CGVector(dx: -6, dy: 0), over: 200, layoutDirection: .leftToRight, canStep: { $0 == .back }) == nil) }

    @Test(arguments: [(99.0, false), (100, true), (400, true), (-300, false)]) func aSwipeCompletesFromTheMiddleOfItsWay(distance: Double, completes: Bool) throws {
        let swipe = try #require(NavigationSwipe.starting(CGVector(dx: 1, dy: 0), over: 200, layoutDirection: .leftToRight, canStep: { _ in true }))
        #expect(swipe.moved(by: distance - 1).completes == completes)
    }

    @Test func aPageFollowsTheFingersAndResistsBeyondItsWay() throws {
        let swipe = try #require(NavigationSwipe.starting(CGVector(dx: -10, dy: 0), over: 200, layoutDirection: .leftToRight, canStep: { _ in true }))
        expectNoDifference(swipe.offset, -10)
        expectNoDifference(swipe.moved(by: -90).offset, -100)
        let (beyond, against) = (swipe.moved(by: -290).offset, swipe.moved(by: 110).offset)
        #expect(beyond < -200)
        #expect(beyond > -300)
        #expect(against > 0)
        #expect(against < 100)
    }
}
