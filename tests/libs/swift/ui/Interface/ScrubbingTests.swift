internal import CustomDump
internal import Interface
internal import SwiftUI
internal import Testing

// --- [TESTS] ---------------------------------------------------------------------------

struct NumericScaleTests {
    private static let fine = ScrubPrecision.fine.multiplier

    private let bounded: NumericScale
    private let unbounded: NumericScale

    init() throws {
        let detent = try #require(NumericScale.NeutralDetent(value: 0, snapTolerance: 0.4))
        bounded = try #require(NumericScale(in: -10...10, step: 1, snaps: true, neutralDetent: detent))
        unbounded = try #require(NumericScale(bounds: .unbounded, step: 5, snaps: true))
    }

    @Test func refusesAnEmptyRangeAStepOfNothingAndADetentOutsideItsRange() {
        #expect(NumericScale(in: 10...10) == nil)
        #expect(NumericScale(bounds: .unbounded, step: 0) == nil)
        #expect(NumericScale(in: 0...10, step: 1, neutralDetent: .init(value: 20)) == nil)
    }

    @Test(arguments: [(-25, -10), (25, 10), (.nan, -10)] as [(Double, Double)]) func keepsAValueWithinItsBounds(value: Double, clamped: Double) { #expect(bounded.clamp(value) == clamped) }

    @Test(arguments: [(0.35, FloatingPointSign.plus, 0), (2.5, .minus, 2), (2.5, .plus, 3)] as [(Double, FloatingPointSign, Double)]) func aValueBetweenTwoStopsGoesTheWayItMoves(
        value: Double, sign: FloatingPointSign, stop: Double
    ) { #expect(bounded.snap(value, moving: sign) == stop) }

    @Test(arguments: [(-10, 0), (0, 0.5), (10, 1)] as [(Double, Double)]) func aValueAndItsFractionNameEachOther(value: Double, fraction: Double) {
        #expect(bounded.fraction(value) == fraction)
        #expect(bounded.value(atFraction: fraction) == value)
    }

    @Test func aTickStandsAtEachStop() { expectNoDifference(bounded.ticks(fitting: 21), (-10...10).map(Double.init)) }

    @Test(
        arguments: [(2, 1, Self.fine, 2.1), (2, -1, Self.fine, 1.9), (2.125, 10, Self.fine, 3.125), (9.95, 1, Self.fine, 10), (-9.95, -1, Self.fine, -10), (2.1, 1, 1, 3), (2.1, -1, 1, 2)]
            as [(Double, Double, Double, Double)]) func aStepWithinARangeEndsAtItsBounds(value: Double, steps: Double, multiplier: Double, next: Double)
    { #expect(bounded.advance(value, steps: steps, scaleMultiplier: multiplier) == next) }

    @Test(arguments: [(10, 2, 10, 110), (10, 1, Self.fine, 10.5), (10, 1, -Self.fine, 9.5), (10.5, 1, 1, 15)] as [(Double, Double, Double, Double)]) func aStepWithoutARangeLandsOnTheNextStop(
        value: Double, steps: Double, multiplier: Double, next: Double
    ) { #expect(unbounded.advance(value, steps: steps, scaleMultiplier: multiplier) == next) }

    @Test func aFineDragMovesBetweenStopsAndAnOrdinaryOneSnaps() {
        #expect(bounded.dragged(from: 2, by: 0.2, precision: .fine) == 2.2)
        #expect(bounded.dragged(from: 2, by: 0.2) == 2)
        #expect(unbounded.dragged(from: 10, by: 2.6) == 25)
    }

    @Test func aFineScrollStartsAtTheValueAndDropsTheRestOfAnEarlierOne() throws {
        let wheel = try #require(unbounded.scrolled(value: 10, cursor: 12, by: 0.1, isPrecise: true, precision: .fine))
        #expect(wheel == (10.5, 10.5))
    }
}

struct ScrubbingTests {
    @Test(arguments: [(LayoutDirection.leftToRight, [], 2), (.leftToRight, .shift, 20), (.rightToLeft, .option, -0.2)] as [(LayoutDirection, EventModifiers, Double)])
    func aDragCountsStepsInReadingDirection(direction: LayoutDirection, modifiers: EventModifiers, steps: Double) {
        let delta = ValueScrubbingMath.signedStepDelta(translation: CGSize(width: 32, height: 0), axis: .horizontal, pointsPerStep: 16, layoutDirection: direction, modifiers: modifiers)
        #expect(delta == steps)
    }

    @Test func anArrowKeyCountsInReadingDirectionAndLeavesShortcutsAlone() {
        let step = ValueScrubbingMath.keyboardDelta(key: .rightArrow, modifiers: [.shift], axes: [.horizontal, .vertical], layoutDirection: .rightToLeft)
        #expect(step?.x == -10)
        #expect(step?.y == 0)
        #expect(ValueScrubbingMath.keyboardDelta(key: .rightArrow, modifiers: [.command], axes: [.horizontal], layoutDirection: .leftToRight)?.x == nil)
    }

    @Test func aCanceledScrubGoesBackToWhereItBegan() {
        var session = ScrubSession(origin: 42.0)
        session.update(99)
        session.update(120)
        let reverted = session.revert()
        #expect(reverted == 42)
    }

    @MainActor @Test func aFieldTellsItsOwnerWhichValueAnEditReplaces() {
        var asked: [[String]] = []
        let field = EditableField<String, String>(id: "name", read: { _ in "newer" }) { _, expected, proposed, _ in
            asked.append([expected, proposed])
            return proposed
        }
        field.commit("typed", replacing: "older")
        field.binding(fallback: "").wrappedValue = "chosen"
        expectNoDifference(asked, [["older", "typed"], ["newer", "chosen"]])
    }
}
