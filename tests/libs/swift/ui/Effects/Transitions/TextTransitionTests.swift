internal import Testing

@testable internal import Effects

// --- [TESTS] ---------------------------------------------------------------------------

struct TextTransitionTests {
    @Test func overlappingGlyphsAreEachRevealedOnce() {
        let kept = [9..<19, 0..<10, 12..<14, 19..<25, 30..<30, 26..<(.infinity)].enumerated().map { index, span in (index, span as Range<Float>) }.separated { $0.1 }
        #expect(kept.map(\.span) == [0..<10, 10..<19, 19..<25])
        #expect(kept.map(\.element.0) == [1, 0, 3])
    }
}
