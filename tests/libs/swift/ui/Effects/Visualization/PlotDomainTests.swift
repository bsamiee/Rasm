internal import Rendering
internal import Testing

@testable internal import Effects

// --- [TESTS] ---------------------------------------------------------------------------

struct PlotDomainTests {
    @Test func aRampWithoutColorsDrawsNothing() throws { #expect(try VisualizationRamp([]).stops == [.zero]) }

    @Test(arguments: [(0...0, 0, 0), (0...0, 3, 1), (0...10, 5, 0.5), (0...10, 25, 2.5), (-.infinity...5, 1, 0)] as [(ClosedRange<Float>, Float, Float)]) func aGoalOfZeroIsFullOnceAnythingIsDone(
        _ goal: ClosedRange<Float>, _ done: Float, _ share: Float
    ) { #expect(goal.share(of: done) == share) }

    @Test func overlappingGlyphsAreEachRevealedOnce() {
        let kept = [9..<19, 0..<10, 12..<14, 19..<25, 30..<30, 26..<(.infinity)].enumerated().map { index, span in (index, span as Range<Float>) }.separated { $0.1 }
        #expect(kept.map(\.span) == [0..<10, 10..<19, 19..<25])
        #expect(kept.map(\.element.0) == [1, 0, 3])
    }
}
