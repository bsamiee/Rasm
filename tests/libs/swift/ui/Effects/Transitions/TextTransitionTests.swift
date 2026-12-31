internal import CustomDump
internal import SwiftUI
internal import Testing

@testable internal import Effects

// --- [TESTS] ---------------------------------------------------------------------------

struct TextTransitionTests {
    @Test func overlappingGlyphsAreEachRevealedOnce() {
        let kept = [9..<19, 0..<10, 12..<14, 19..<25, 30..<30, 26..<(.infinity)].enumerated().map { index, span in (index, span as Range<Float>) }.separated { $0.1 }
        #expect(kept.map(\.span) == [0..<10, 10..<19, 19..<25])
        #expect(kept.map(\.element.0) == [1, 0, 3])
    }

    @Test func aTextLeavesRoomForTheWayItsLettersCome() {
        let profile = TextTransition.Profile(rise: 6, blur: 2)
        let padding = [Axis.horizontal, .vertical].map { axis in TextTransition(elapsed: 0, stagger: 0, duration: 1, axis: axis, profile: profile).displayPadding }
        expectNoDifference(padding, [EdgeInsets(top: 2, leading: 0, bottom: 8, trailing: 0), EdgeInsets(top: 0, leading: 8, bottom: 0, trailing: 8)])
    }
}
