internal import CoreGraphics
internal import CustomDump
internal import SwiftUI
internal import Testing

@testable internal import Interface

// --- [FIXTURES] ------------------------------------------------------------------------

private let parts: [NotchSlot: CGSize] = [.leading: CGSize(width: 40, height: 20), .trailing: CGSize(width: 100, height: 20)]

private func scene(_ sizes: [NotchSlot: CGSize], wing: CGFloat = 600, isRightToLeft: Bool = false) -> NotchScene {
    let geometry = NotchGeometry(screenFrame: CGRect(x: 0, y: 0, width: 1512, height: 982), notchWidth: 180, notchHeight: 38, menuBarHeight: 38, leftWingWidth: wing, rightWingWidth: wing)
    return NotchScene(geometry: geometry, sizes: sizes, isRightToLeft: isRightToLeft)
}

// --- [TESTS] ---------------------------------------------------------------------------

struct NotchSceneTests {
    @Test(
        arguments: [(40, 60, 100, 100, .split), (120, 60, 100, 200, .gathered(.trailing)), (60, 120, 200, 100, .gathered(.leading)), (120, 60, 100, 100, .folded), (0, 0, 0, 0, .split)]
            as [(CGFloat, CGFloat, CGFloat, CGFloat, NotchArrangement)]) func partsOfAStripMoveToTheSideThatHoldsThemBothAndHideWhereNoneDoes(
            left: CGFloat, right: CGFloat, leftRoom: CGFloat, rightRoom: CGFloat, arrangement: NotchArrangement
        )
    { expectNoDifference(NotchArrangement(left: left, right: right, leftRoom: leftRoom, rightRoom: rightRoom), arrangement) }

    @Test(arguments: [(false, 618, 854), (true, 854, 558)] as [(Bool, CGFloat, CGFloat)]) func partsOfUnequalWidthLeaveTheHousingFree(isRightToLeft: Bool, leading: CGFloat, trailing: CGFloat) {
        let scene = scene(parts, isRightToLeft: isRightToLeft)
        expectNoDifference([NotchSlot.leading, .trailing].map { scene.span(of: $0).minX }, [leading, trailing])
    }

    @Test func aClosedNotchIsAsWideAsItsParts() { expectNoDifference(scene(parts).frame(in: .closed), CGRect(x: 606, y: 944, width: 360, height: 38)) }

    @Test func aNotchWhoseMenusLeaveNoRoomShowsItsHousingAlone() {
        let crowded = scene(parts, wing: 60)
        expectNoDifference(crowded.frame(in: .closed), CGRect(x: 666, y: 944, width: 180, height: 38))
        #expect(crowded.isFolded)
    }

    @Test func anOpenNotchTakesTheSizeOfItsContent() { expectNoDifference(scene([.body: CGSize(width: 300, height: 100)]).frame(in: .open), CGRect(x: 594, y: 828, width: 324, height: 154)) }

    @Test func aNotchWithoutAHousingStandsInTheMiddleOfItsScreen() {
        let floating = NotchScene(geometry: NotchGeometry(screenFrame: CGRect(x: 0, y: 0, width: 1920, height: 1080)), sizes: parts)
        expectNoDifference(floating.frame(in: .closed).midX, 960)
    }

    @Test(arguments: [NotchStage.closed, .peeking, .open]) func theWindowOfANotchHoldsEveryStageAndTakesNoPressBesideIt(stage: NotchStage) {
        var scene = scene(parts.merging([.before: CGSize(width: 30, height: 30), .below: CGSize(width: 200, height: 40)]) { first, _ in first })
        scene.peek = CGSize(width: 280, height: 60)
        let (window, frame) = (scene.envelope, scene.frame(in: stage))
        expectNoDifference(([frame] + scene.accessories(in: stage)).filter { !window.contains($0) }, [])
        #expect(scene.contains(CGPoint(x: frame.midX - window.minX, y: 10), in: stage, of: window))
        #expect(!scene.contains(CGPoint(x: frame.maxX - window.minX + 2, y: 10), in: stage, of: window))
    }

    @Test func aPeekHangsBelowTheStripAndLeavesItWhereItIs() {
        var scene = scene(parts)
        let closed = scene.frame(in: .closed)
        scene.peek = CGSize(width: 400, height: 60)
        expectNoDifference(scene.frame(in: .closed), closed)
        expectNoDifference(scene.frame(in: .peeking), CGRect(x: 574, y: 876, width: 424, height: 106))
    }
}
