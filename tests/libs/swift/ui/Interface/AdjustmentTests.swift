internal import Color
internal import CustomDump
internal import Foundation
internal import PropertyBased
internal import SwiftUI
internal import TestSupport
internal import Testing

@testable internal import Interface

// --- [FIXTURES] ------------------------------------------------------------------------

struct EditedProbe<Value: Equatable>: View {
    @Edited private var value: Value
    private let report: (EditSession<Value>) -> Void

    init(_ value: Edited<Value>, report: @escaping (EditSession<Value>) -> Void) { (_value, self.report) = (value, report) }

    var body: some View {
        report($value)
        return Color.clear
    }
}

private enum Refusal: Error, Equatable {
    case odd(Int)
    case negative(Int)

    static func halved(_ value: Int) throws(Self) -> Int {
        switch value % 2 {
        case 0: return value / 2
        default: throw .odd(value)
        }
    }

    static func doubled(_ value: Int) throws(Self) -> Int {
        switch value {
        case ..<0: throw .negative(value)
        default: return value * 2
        }
    }
}

// --- [TESTS] ---------------------------------------------------------------------------

struct NumericScaleTests {
    @Test func logarithmicAttractionIsIndependentOfTheNumberOfDecades() {
        let scale = NumericScale.logarithmic(1e-250...1e250).attracting([1], within: .distance(0.02))
        #expect(scale.snap(1.01) == 1)
        #expect(scale.snap(1.03) == 1.03)
        #expect(scale.attracting(within: .distance(0.04)).snap(1.03) == 1)
        #expect(scale.snap(1.01, bypassingAttraction: true) == 1.01)
        #expect(NumericScale.logarithmic(0...100).isEmpty)
    }

    @Test func aChoiceScaleRequiresFiniteValuesAndVisitsEachOnce() throws {
        #expect(NumericScale.choices([1, .nan]) == nil)
        #expect(NumericScale.choices([.infinity, 2]) == nil)
        let scale = try #require(NumericScale.choices([8.0, 4, 4, 2].reversed()))
        expectNoDifference(scale.ticks(fitting: 3), [2, 4, 8])
    }

    // --- [BOUNDS]

    @Test(
        arguments: [
            (NumericScale(in: 0...14.9, step: 15), [0, 14.9]), (NumericScale(in: 0...10, step: 0), []), (NumericScale(in: 0...10, step: -3), []), (NumericScale(in: 0...10, step: .nan), []),
            (NumericScale(in: 0...10, step: .infinity), []), (NumericScale(in: 5...5, step: 1), [5]), (NumericScale(in: 0...1e300, step: 1e-300), []), (NumericScale(step: 1), [])
        ] as [(NumericScale, [Double])]) func aScaleOfAnyStepAndRangeHasAFiniteNumberOfTicks(scale: NumericScale, ticks: [Double])
    { #expect(scale.ticks(fitting: 100) == ticks) }

    @Test(
        arguments: [
            NumericScale(in: 0...14.9, step: 15), NumericScale(in: 0...10, step: 0), NumericScale(in: 0...10, step: -3), NumericScale(in: 0...10, step: .nan), NumericScale(in: 5...5, step: 1),
            NumericScale(in: 0...1e300, step: 1e-300), NumericScale(step: 1)
        ], [-Double.infinity, -1, 0, 0.4, 5, 14.9, 1e300, .infinity, .nan]) func aScaleOfAnyStepAndRangeAnswersInsideItsRange(scale: NumericScale, value: Double)
    {
        let answers = [scale.clamp(value), scale.snap(value), scale.nearestStop(to: value), scale.advance(value, by: 1), scale.advance(value, by: -.infinity), scale.value(at: value)]
        #expect(answers.allSatisfy(scale.range.contains))
        #expect(0...1 ~= scale.fraction(of: value))
    }

    @Test(arguments: [(100, 0, 4), (100, -5, 4), (100, 50, 0), (0, 0, 0), (.greatestFiniteMagnitude, 0, 4)] as [(CGFloat, CGFloat, Int)]) func aTrackOfAnyLengthAndSpacingDrawsWhatFits(
        length: CGFloat, spacing: CGFloat, count: Int
    ) { #expect(NumericScale(in: 0...3, step: 1).ticks(along: length, every: spacing).count == count) }

    @Test(.timeLimit(.minutes(1))) func ticksFarFromZeroEnd() {
        let far = NumericScale(in: 0...1e300, step: 1).restricted(to: 1e299...1e299)
        #expect(far.ticks(fitting: 10) == [1e299])
        let marks = NumericScale().marks(around: 1e300, along: 40, every: 10)
        #expect(marks.map(\.index) == [1e300])
        #expect(marks.map(\.value) == [1e300])
        #expect(NumericScale(in: 0...10, step: 1).marks(around: 5, along: 10, every: 10).map(\.value) == [4, 5, 6])
    }

    @Test func aPartialStepMarksTheEndOnceAtTheNextIndex() {
        let marks = NumericScale(in: 0...10, step: 3).marks(around: 10, along: 40, every: 10)
        #expect(marks.map(\.index) == [0, 1, 2, 3, 4])
        #expect(marks.map(\.value) == [0, 3, 6, 9, 10])
    }

    @Test func aNeutralCannotIntroduceAnExtraStopOnARequiredGrid() throws {
        let grid = try #require(NumericScale(in: 0...10, position: .linear, stops: .grid(3), neutral: 4, neutralReach: 1))
        #expect(!grid.isStop(4))
        #expect(grid.snap(4) == 3)
        #expect(grid.restricted(to: 4...5).isEmpty)
    }

    // --- [STOPS]

    @Test func everyValueSnapsToTheNearestOfTheStopsDrawn() async {
        await propertyCheck(
            input: Gen.int(in: -50...50), Gen.int(in: 1...400), Gen.int(in: 1...90), Gen.double(in: 0...1),
            perform: { lower, length, step, fraction in
                let range = Double(lower) / 10...Double(lower + length) / 10
                let scale = NumericScale(in: range, step: Double(step) / 10)
                let ticks = scale.ticks(fitting: 500)
                let value = scale.value(at: fraction)
                let distance = ticks.map { abs($0 - value) }.min()
                #expect(ticks.first == range.lowerBound && ticks.last == range.upperBound)
                #expect(ticks.contains(scale.snap(value)))
                #expect(abs(scale.snap(value) - value) == distance)
            }, sourceLocation: #Testing::sourceLocation)
    }

    @Test func stopsReadAsTheDecimalsAPersonTypes() {
        #expect(NumericScale(in: 0...1, step: 0.1).ticks(fitting: 20) == [0, 0.1, 0.2, 0.3, 0.4, 0.5, 0.6, 0.7, 0.8, 0.9, 1])
        let third: Double = 1.0 / 3
        let thirds: [Double] = [0, third, 2 * third, 1]
        #expect(NumericScale(in: 0...1, step: third).ticks(fitting: 20) == thirds)
        #expect(NumericScale(in: 0...1, step: 0.1).advance(0.2, by: 1) == 0.3)
        #expect(NumericScale(in: 0...10, step: 1).advance(2.2, by: 0.1) == 2.3)
    }

    @Test(arguments: [(-0.3, 0.0, 0.0), (0.6, 0, 1), (4.3, 4.5, 4.5), (4.9, 4.5, 4.5), (4.96, 4.5, 5)]) func aNeutralValueDrawsInWhatComesNearAndIsAStop(
        value: Double, neutral: Double, expected: Double
    ) { #expect(NumericScale(in: -10...10, step: 1, neutral: neutral, neutralReach: 0.45).snap(value) == expected) }

    @Test func aNarrowedScaleKeepsTheStopsOfTheWholeOne() {
        let scale = NumericScale(in: 0...10, step: 3).restricted(to: 2...8)
        #expect(scale.ticks(fitting: 10) == [3, 6])
        #expect([scale.snap(10), scale.advance(6, by: 1), scale.advance(3, by: -1)] == [6, 6, 3])
        #expect(NumericScale(in: 0...10).restricted(to: 12...20).range == 10...10)
    }

    @Test(arguments: [(0...10, [0, 3, 6, 9, 10], true), (2...8, [3, 6], true), (3...3, [3], false), (4...5, [], false)] as [(ClosedRange<Double>, [Double], Bool)])
    func aGridThatMustBeKeptOffersNothingBetweenItsStops(limits: ClosedRange<Double>, stops: [Double], canMove: Bool) throws {
        let scale = try #require(NumericScale(in: 0...10, position: .linear, stops: .grid(3))).restricted(to: limits)
        #expect(scale.ticks(fitting: 10) == stops)
        #expect(scale.isEmpty == stops.isEmpty)
        #expect(scale.canMove == canMove)
    }

    @Test(arguments: [(.preferred(3), false, 4.5), (.preferred(3), true, 4.4), (.grid(3), false, 6), (.grid(3), true, 3)] as [(NumericScale.Stops, Bool, Double)])
    func aFineMoveIsDrawnToNoValueAndStillEndsOnARequiredStop(stops: NumericScale.Stops, isFine: Bool, expected: Double) throws {
        let scale = try #require(NumericScale(in: 0...10, position: .linear, stops: stops)).attracting([4.5], within: .fraction(0.1))
        #expect(scale.snap(4.4, bypassingAttraction: isFine) == expected)
        #expect(scale.snap(4.5, bypassingAttraction: isFine) == (stops == .grid(3) ? 6 : 4.5))
    }

    @Test(
        arguments: [
            (0...10, .logarithmic, .continuous), (-1...10, .logarithmic, .continuous), (1...10, .linear, .values([])), (2...3, .linear, .subsets(of: 5)),
            (2_049...2_049, .linear, .subsets(of: 4_095, significantBits: 11)), (16_777_217...16_777_217, .linear, .subsets(of: .max, significantBits: 24))
        ] as [(ClosedRange<Double>, NumericScale.Position, NumericScale.Stops)]) func aScaleWithNothingToChooseIsNone(
            range: ClosedRange<Double>, position: NumericScale.Position, stops: NumericScale.Stops
        )
    { #expect(NumericScale(in: range, position: position, stops: stops) == nil) }

    // --- [LOGARITHMS]

    @Test(arguments: [(1...100, 10), (.leastNonzeroMagnitude...(.greatestFiniteMagnitude), 1), (1e300...1e300.nextUp.nextUp, 1e300.nextUp)] as [(ClosedRange<Double>, Double)])
    func aLogarithmicTrackReachesItsEndsAndFindsTheMiddleAgain(range: ClosedRange<Double>, middle: Double) throws {
        let scale = try #require(NumericScale(in: range, position: .logarithmic))
        #expect([range.lowerBound, range.upperBound].map(scale.fraction) == [0, 1])
        #expect((0.25...0.75).contains(scale.fraction(of: middle)))
        #expect(abs(scale.value(at: scale.fraction(of: middle)) - middle) <= max(1e-11, middle.ulp / 2))
    }

    @Test(arguments: [(.logarithmic, 10), (.linear, 1)] as [(NumericScale.Position, Double)]) func theNearestStopIsTheNearestOnTheTrack(position: NumericScale.Position, stop: Double) throws {
        #expect(try #require(NumericScale(in: 1...100, position: position, stops: .values([1, 10, 100]))).nearestStop(to: 4) == stop)
    }

    // --- [SUBSETS]

    @Test(
        arguments: [
            (33_554_432...33_554_436, .max - 1, 32, [33_554_432, 33_554_434, 33_554_436]), (33_554_432...33_554_436, .max - 1, 24, [33_554_432, 33_554_436]), (2_049...2_051, 4_095, 11, [2_050]),
            (2_047...4_095, 0x17ff, 11, [2_047]), (2_047...4_096, 0x17ff, 11, [2_047, 4_096]), (1_073_741_823...2_147_483_648, 0xbfff_ffff, 32, [1_073_741_823, 2_147_483_648]), (1...4, 5, 32, [1, 4]),
            (3...3, 3, 32, [3]), (16_777_217...16_777_217, .max, 32, [16_777_217])
        ] as [(ClosedRange<Double>, UInt32, Int, [Double])]) func aMaskOffersTheNumbersItsBitsMakeAndAStepVisitsEach(range: ClosedRange<Double>, mask: UInt32, bits: Int, numbers: [Double]) throws
    {
        let scale = try #require(NumericScale(in: range, position: .linear, stops: .subsets(of: mask, significantBits: bits)))
        #expect(scale.ticks(fitting: 10) == numbers)
        let (earlier, later): ([Double], [Double]) = (Array(numbers.dropLast()), Array(numbers.dropFirst()))
        let (up, down): ([Double], [Double]) = (earlier.map { number in scale.advance(number, by: 1) }, later.map { number in scale.advance(number, by: -1) })
        #expect(up == later)
        #expect(down == earlier)
    }

    // --- [STEPS]

    @Test(arguments: [(2.1, 1.0, 3.0), (2.1, -1, 2), (2.1, 0, 2.1), (9.5, 10, 10), (0.7, 1, 1), (2, 0.1, 2.1), (9.95, 0.1, 10), (2.125, 0.1, 2.225)])
    func aStepLeavesForTheNextStopAndAPartOfAStepMovesFreely(value: Double, steps: Double, expected: Double) { #expect(NumericScale(in: 0...10, step: 1).advance(value, by: steps) == expected) }

    @Test func aStepReachesEveryStopFromEveryOther() {
        let scale = NumericScale(in: 1000...1001, step: 0.1)
        let up = sequence(first: 1000) { value in value < 1001 ? scale.advance(value, by: 1) : nil }.prefix(20)
        let down = sequence(first: 1001) { value in value > 1000 ? scale.advance(value, by: -1) : nil }.prefix(20)
        #expect(Array(up) == scale.ticks(fitting: 20))
        #expect(down.reversed() == scale.ticks(fitting: 20))
    }

    @Test func aNumberLineWithoutEndsCountsItsStepsFromZero() {
        #expect(NumericScale(step: 5).advance(10, by: 20) == 110)
        #expect(NumericScale(step: 5).snap(-12.6) == -15)
        #expect(NumericScale(in: 3...(.infinity), step: 5).advance(3, by: 1) == 8)
    }

    // --- [HAND]

    @Test func aHandNeverMovesAValueAgainstItself() {
        let scale = NumericScale(in: 0...10, step: 1)
        #expect(scale.resting(at: 2.35, from: 2.3) == 2.3)
        #expect(scale.resting(at: 2.6, from: 2.3) == 3)
        #expect(scale.resting(at: 2.25, from: 2.3) == 2)
        #expect(scale.resting(at: 2.4) == 2)
        #expect(scale.resting(at: 2.347, from: 2, factor: 0.1) == 2.35)
    }

    @Test(
        arguments: [(0...1.0, 0.413_720_4, 0.414), (0...100, 41.372_04, 41.4), (0...1_000_000, 413_720.4, 414_000), (0...10.66, 10.66, 10.66), (0...(1.0 / 3), 1.0 / 3, 1.0 / 3)]
            as [(ClosedRange<Double>, Double, Double)]) func aValueWithoutStepsHoldsAsManyDigitsAsAHandCanAim(range: ClosedRange<Double>, cursor: Double, expected: Double)
    { #expect(NumericScale(in: range).resting(at: cursor) == expected) }
}

struct NumericFormatTests {
    private let english = Locale(identifier: "en_US")

    // --- [READING]

    @Test(arguments: [
        ("42", 42), ("1,920/2", 960), ("24 * 3", 72), ("2+3*4", 14), ("(2+3)*4", 20), ("2*(3-(1-5))", 14), ("10-4-3", 3), ("100/5/2", 10), ("6/-2", -3), ("3--5", 8), ("-(2+3)", -5),
        ("8 ÷ 2 × 3 − 1", 11)
    ]) func aFieldCalculates(text: String, expected: Double) { #expect(FloatingPointFormatStyle<Double>.number.number(in: text, locale: english) == expected) }

    @Test(arguments: ["", " ", "abc", "1+", "*2", "1 2", "(1", "1)", "()", "1/0", "0/0", "12px", "1..2+"]) func aFieldRefusesWhatHasNoFiniteResult(text: String) {
        #expect(FloatingPointFormatStyle<Double>.number.number(in: text, locale: english) == nil)
    }

    @Test(
        .timeLimit(.minutes(1)),
        arguments: [
            (String(repeating: "(", count: 100_000) + "7" + String(repeating: ")", count: 100_000), 7), (String(repeating: "(", count: 100_000), nil),
            (String(repeating: "1+", count: 100_000) + "1", 100_001), (String(repeating: "9", count: 100_000), nil)
        ] as [(String, Double?)]) func aLongPasteIsReadInOnePassWithoutRecursion(text: String, expected: Double?)
    { #expect(FloatingPointFormatStyle<Double>.number.number(in: text, locale: english) == expected) }

    @Test func aNumberTypedIntoAPercentOrMoneyFieldIsInItsUnit() {
        #expect(FloatingPointFormatStyle<Double>.Percent.percent.number(in: "50%", locale: english) == 0.5)
        #expect(FloatingPointFormatStyle<Double>.Percent.percent.number(in: "50", locale: english) == 0.5)
        #expect(FloatingPointFormatStyle<Double>.Percent.percent.number(in: "25*2", locale: english) == 0.5)
        #expect(FloatingPointFormatStyle<Double>.Currency.currency(code: "USD").number(in: "$12.50*2", locale: english) == 25)
        #expect(FloatingPointFormatStyle<Double>.Currency.currency(code: "USD").number(in: "12.50", locale: english) == 12.5)
    }

    @Test func aFormatThatRoundsOneToNothingRefusesANumber() { #expect(FloatingPointFormatStyle<Double>.number.scale(0.001).precision(.fractionLength(0)).number(in: "7", locale: english) == nil) }

    // --- [WRITING]

    @Test func aNumberIsWrittenAndReadInTheLanguageOfTheView() {
        let style = FloatingPointFormatStyle<Double>.number
        #expect(style.text(1234.5, on: NumericScale(), locale: Locale(identifier: "de_DE")) == "1.234,5")
        #expect(style.number(in: "1.234,5", locale: Locale(identifier: "de_DE")) == 1234.5)
        #expect(style.number(in: "1,5+1", locale: Locale(identifier: "de_DE")) == 2.5)
    }

    @Test func neighboringStepsNeverReadAlike() {
        let whole = FloatingPointFormatStyle<Double>.number.precision(.fractionLength(0))
        #expect(whole.text(2, on: NumericScale(in: 0...10, step: 1), locale: english) == "2")
        #expect(whole.text(0.25, on: NumericScale(in: 0...1, step: 0.05), locale: english) == "0.25")
        #expect(FloatingPointFormatStyle<Double>.Percent.percent.text(0.005, on: NumericScale(in: 0...1, step: 0.005), locale: english) == "0.5%")
    }
}

struct AdjustmentTests {
    private let steps = AdjustableAxis(Text(verbatim: "Value"), on: NumericScale(in: 0...100, step: 1)) { _, _ in Text(verbatim: "") }

    private func adjustment(_ parts: [AdjustableAxis], _ pointer: AdjustmentPointer, layoutDirection: LayoutDirection = .leftToRight, metrics: AdjustmentMetrics = .init()) -> Adjustment {
        Adjustment(parts: parts, pointer: pointer, metrics: metrics, distance: 10, size: CGSize(width: 100, height: 100), layoutDirection: layoutDirection, thumbRadius: 5)
    }

    private func drag(_ adjustment: Adjustment, _ values: SIMD2<Double>, from start: CGFloat, to end: CGFloat, modifiers: EventModifiers = []) -> SIMD2<Double> {
        var drag = Drag(configuration: Drag.Configuration(minimumDistance: 0))
        let (first, last) = (CGPoint(x: start, y: 50), CGPoint(x: end, y: 50))
        let events: [Drag.Event] = [.began(location: first, timestamp: 0, modifiers: modifiers), .changed(location: last, timestamp: 1, modifiers: modifiers)]
        let samples = events.compactMap { event in drag.receive(event)?.sample }
        return samples.reduce((hold: adjustment.hold(at: first, values: values), values: values)) { held, sample in
            adjustment.move(held.hold, by: sample.delta, modifiers: sample.modifiers, values: held.values)
        }.values
    }

    // --- [TRACK]

    @Test func aTrackRunsFromTheLeadingEdgeAndUpward() {
        let (area, size) = (CGRect(x: 10, y: 0, width: 100, height: 20), CGSize(width: 130, height: 20))
        let forward = AdjustmentTrack(in: area, of: size, along: .horizontal, isReversed: false, layoutDirection: .leftToRight)
        let mirrored = AdjustmentTrack(in: area, of: size, along: .horizontal, isReversed: false, layoutDirection: .rightToLeft)
        let upright = AdjustmentTrack(in: area, of: size, along: .vertical, isReversed: false, layoutDirection: .rightToLeft)
        #expect([10, 60, 110].map(forward.fraction) == [0, 0.5, 1])
        #expect([20, 70, 120].map(mirrored.fraction) == [1, 0.5, 0])
        #expect([0, 10, 20].map(upright.fraction) == [1, 0.5, 0])
        #expect([0, 0.5, 1].map(mirrored.position) == [120, 70, 20])
    }

    // --- [HAND]

    @Test(
        arguments: [
            (1, EventModifiers(), false, AdjustmentMetrics.Activation.step(at: 1.25)), (2, [], true, .edit), (2, [], false, nil), (3, [], true, nil), (1, .option, false, .reset),
            (2, .option, true, nil), (1, .control, false, nil), (1, .command, false, nil)
        ] as [(Int, EventModifiers, Bool, AdjustmentMetrics.Activation?)]) func aCenteredBarWaitsForOneClickAndEditsOnAMatchingSecondClick(
            count: Int, modifiers: EventModifiers, repeats: Bool, expected: AdjustmentMetrics.Activation?
        )
    {
        var press = Contact(start: .zero, location: .zero, localLocation: .zero, timestamp: 0.875, modifiers: modifiers)
        press.clickCount = count
        let activation = AdjustmentMetrics().centered.activation(for: press, isRepeat: repeats, canEdit: true, canReset: true, doubleClickInterval: 0.375)
        #expect(activation == expected)
    }

    @Test(arguments: [(10, 3), (40, 4), (90, 5)] as [(CGFloat, Double)]) func aCenteredBarStepsTowardTheClick(x: CGFloat, expected: Double) {
        let axis = AdjustableAxis("Value", on: NumericScale(in: 0...10, step: 1))
        let bar = adjustment([axis], .position(), metrics: AdjustmentMetrics().centered)
        #expect(bar.step(0, toward: CGPoint(x: x, y: 50), factor: 1, values: SIMD2(4, 0)).x == expected)
    }

    @Test(arguments: [(.shift, 55), ([.shift, .command], 51), (.option, 60)] as [(EventModifiers, Double)]) func centeredPrecisionAndAttractionAreIndependent(
        modifiers: EventModifiers, expected: Double
    ) {
        let axis = AdjustableAxis("Value", on: NumericScale(in: 0...100, step: 1).attracting([55], within: .fraction(0.045)))
        let bar = adjustment([axis], .position(), metrics: AdjustmentMetrics().centered)
        #expect(drag(bar, SIMD2(50, 0), from: 50, to: 60, modifiers: modifiers).x == expected)
    }

    @Test func aCenteredBarHonorsExplicitShortcutAssignments() {
        let metrics = AdjustmentMetrics(coarse: .shift, fine: .option, bypass: .option).centered
        #expect(metrics.response(to: .shift).factor == metrics.coarseFactor)
        #expect(metrics.response(to: .option).bypassesAttraction)
    }

    @Test func cancellingFineMovementAlsoRestoresAttractionInTheDefaultControl() {
        let axis = AdjustableAxis("Value", on: NumericScale(in: 0...100, step: 1).attracting([62], within: .fraction(0.03)))
        #expect(drag(adjustment([axis], .position()), SIMD2(50, 0), from: 50, to: 60, modifiers: [.shift, .option]).x == 62)
    }

    @Test func aRulerFollowsTheHandAndALabelCountsWithIt() {
        #expect(drag(adjustment([steps], .steps(every: 10)), SIMD2(50, 0), from: 40, to: 60).x == 52)
        #expect(drag(adjustment([steps], .steps(every: 10, movesScale: true)), SIMD2(50, 0), from: 40, to: 60).x == 48)
        #expect(drag(adjustment([steps], .steps(every: 10), layoutDirection: .rightToLeft), SIMD2(50, 0), from: 40, to: 60).x == 48)
        #expect(drag(adjustment([steps], .steps(every: 10)), SIMD2(50, 0), from: 40, to: 50, modifiers: .option).x == 50.1)
    }

    @Test(
        arguments: [(SIMD2(20, 80), 30, 30, SIMD2(30, 80)), (SIMD2(20, 80), 90, 90, SIMD2(20, 90)), (SIMD2(50, 50), 50, 70, SIMD2(50, 70)), (SIMD2(50, 50), 50, 30, SIMD2(30, 50))]
            as [(SIMD2<Double>, CGFloat, CGFloat, SIMD2<Double>)]) func aDragMovesTheNearestThumbAndSeparatesOverlappingThumbs(
            values: SIMD2<Double>, start: CGFloat, end: CGFloat, expected: SIMD2<Double>
        )
    { #expect(drag(adjustment([steps, steps], .position()), values, from: start, to: end) == expected) }

    @Test(arguments: [(52, 52, 50), (52, 62, 60), (30, 30, 30), (30, 45, 45)] as [(CGFloat, CGFloat, Double)]) func aPressOnTheThumbMovesItFromWhereItIsAndOneBesideItBringsItAlong(
        start: CGFloat, end: CGFloat, value: Double
    ) { #expect(drag(adjustment([steps], .position()), SIMD2(50, 0), from: start, to: end).x == value) }

    @Test func aRangeKeepsItsLeastSpan() {
        #expect(SIMD2(20.0, 80.0).limits(on: NumericScale(in: 0...100, step: 1), leastSpan: 10).map(\.range) == [0...70, 30...100])
        #expect(SIMD2(20.0, 80.0).limits(on: NumericScale(in: 0...100, step: 1), leastSpan: .nan).map(\.range) == [0...80, 20...100])
        #expect(SIMD2(20.0, 80.0).limits(on: NumericScale(in: 0...100, step: 1), leastSpan: 110).map(\.isEmpty) == [true, true])
    }

    @Test(arguments: [(-4.0...13, [-3.0, 10, 12], true), (11...13, [12], false)]) func fieldLimitsPreserveTheGridBeyondTheTrack(limits: ClosedRange<Double>, admitted: [Double], moves: Bool) throws {
        let scale = try #require(NumericScale(in: 0...10, position: .linear, stops: .grid(3)))
        let field = scale.field(in: limits)
        #expect(admitted.map { field.snap($0) } == admitted)
        #expect(scale.fraction(of: 12) == 1)
        #expect(scale.restricted(to: limits).canMove == moves)
        #expect(field.isStop(12))
    }

    // --- [KEYS]

    @Test func arrowsMoveTheirOwnAxisAndEndGoesToTheLimit() {
        let (line, plane) = (adjustment([steps], .position()), adjustment([steps, steps.along(.vertical)], .position()))
        #expect(line.press(.up, factor: 1, only: nil, values: SIMD2(50, 0)) == SIMD2(51, 0))
        #expect(line.press(.end, factor: 1, only: nil, values: SIMD2(50, 0)) == SIMD2(100, 0))
        #expect(plane.press(.up, factor: 1, only: nil, values: SIMD2(50, 50)) == SIMD2(50, 51))
        #expect(plane.press(.left, factor: 10, only: nil, values: SIMD2(50, 50)) == SIMD2(40, 50))
        #expect(plane.press(.right, factor: 1, only: nil, values: SIMD2(50, 50), reversedAxes: .horizontal) == SIMD2(49, 50))
        #expect(plane.press(.up, factor: 1, only: nil, values: SIMD2(50, 50), reversedAxes: .horizontal) == SIMD2(50, 51))
        #expect(plane.press(.up, factor: 1, only: nil, values: SIMD2(50, 50), reversedAxes: .vertical) == SIMD2(50, 49))
        #expect(plane.press(.pageUp(), factor: 1, only: nil, values: SIMD2(50, 50), reversedAxes: .vertical) == SIMD2(50, 40))
        #expect(plane.press(.end, factor: 1, only: nil, values: SIMD2(50, 50), reversedAxes: [.horizontal, .vertical]) == SIMD2(100, 100))
    }
}

@MainActor struct EditTests {
    @Binding(storing: 1.0) private var value: Double

    @Test func aCancelledEditGivesBackWhereItBegan() {
        var edit = Edit(of: $value, commit: .continuously)
        edit = edit.applying({ _ in 5 }, transaction: edit.source.transaction)
        #expect(value == 5)
        edit.end(reverting: true)
        #expect(value == 1)
    }

    @Test func anEditThatCommitsAtItsEndWritesOnce() {
        var writes: [Double] = []
        let source = Binding(get: { writes.last ?? value }, set: { writes.append($0) })
        var edit = Edit(of: source, commit: .atEnd)
        edit = edit.applying({ _ in 3 }, transaction: edit.source.transaction)
        edit = edit.applying({ _ in 5 }, transaction: edit.source.transaction)
        #expect(writes.isEmpty)
        #expect(edit.value == 5)
        edit.end(reverting: false)
        #expect(writes == [5])
    }

    @Test func aChangeMadeElsewhereWinsOverTheEdit() {
        var edit = Edit(of: $value, commit: .continuously)
        edit = edit.applying({ _ in 5 }, transaction: edit.source.transaction)
        value = 9
        edit = edit.applying({ _ in 6 }, transaction: edit.source.transaction)
        #expect(value == 9)
        #expect(edit.end(reverting: true) == nil)
        #expect(value == 9)
    }

    @Test func anEditIsUndoneInOneStepAndDoneAgain() throws {
        let manager = UndoManager()
        var edit = Edit(of: $value, commit: .continuously)
        edit = edit.applying({ _ in 5 }, transaction: edit.source.transaction)
        edit = edit.applying({ _ in 7 }, transaction: edit.source.transaction)
        let previous = try #require(edit.end(reverting: false))
        manager.registerUndo(to: previous, in: $value, named: "Change Value")
        #expect(manager.undoActionName == "Change Value")
        manager.undo()
        #expect(value == 1)
        manager.redo()
        #expect(value == 7)
        manager.undo()
        #expect(value == 1)
    }

    @Test func anEditThatChangesNothingLeavesNoStep() {
        var edit = Edit(of: $value, commit: .continuously)
        edit = edit.applying({ _ in 5 }, transaction: edit.source.transaction)
        edit = edit.applying({ _ in 1 }, transaction: edit.source.transaction)
        #expect(edit.end(reverting: false) == nil)
    }
}

@MainActor struct EditedTests {
    @Binding(storing: 1.0) private var value: Double

    private func session<Value: Equatable>(of value: Edited<Value>, commit: EditCommit = .continuously) throws -> EditSession<Value> {
        var session: EditSession<Value>?
        _ = Offscreen().host(EditedProbe(value) { found in session = found }.editCommit(commit), size: CGSize(width: 10, height: 10))
        return try #require(session)
    }

    @Test func aHandReplacedByAnotherChangesNothingWhenItLetsGoLate() throws {
        var changes: [Bool] = []
        let field = try session(of: Edited($value) { isEditing in changes.append(isEditing) })
        let (first, second) = (field.begin(), field.begin())
        first.set(99)
        first.end(reverting: true)
        second.set(12)
        #expect(value == 12)
        first.set(99)
        second.end(reverting: true)
        #expect(value == 1)
        #expect(!field.isActive)
        #expect(changes == [true, false, true, false])
    }

    @Test(arguments: [true, false]) func anEditStartedByACallbackKeepsOwnership(replaceOnBegin: Bool) throws {
        var changes: [Bool] = []
        var replacements: [Bool: () -> Void] = [:]
        var successor: EditSession<Double>?
        let field = try session(
            of: Edited($value) { editing in
                changes.append(editing)
                replacements.removeValue(forKey: editing)?()
            })
        replacements[replaceOnBegin] = { successor = field.begin() }
        let first = field.begin()
        first.end()
        let current = try #require(successor)
        current.set(7)
        first.begin().set(99)
        first.end(reverting: true)
        #expect(current.isActive)
        #expect(value == 7)
        current.end(reverting: true)
        #expect(value == 1)
        #expect(changes == [true, false, true, false])
    }

    @Test func aFieldWritesNothingWhileAnotherHandHoldsItsValue() throws {
        let field = try session(of: Edited($value))
        let hand = field.begin()
        hand.set(7)
        field.set(3)
        #expect(value == 7)
        hand.end()
        field.set(3)
        #expect(value == 3)
    }

    @Test func aValueAlreadyHeldIsNotTakenBySomeOtherGesture() throws {
        let field = try session(of: Edited($value))
        let hand = try #require(field.claim())
        hand.set(7)
        #expect(field.claim()?.value == nil)
        #expect(value == 7)
        hand.end()
        let next = try #require(field.claim())
        #expect(next.value == 7)
        next.end()
    }

    @Test(arguments: [(false, 5, true), (true, 3, false)] as [(Bool, Double, Bool)]) func aPanelInsideAnEditKeepsOrTakesBackItsOwnChangeAlone(reverting: Bool, written: Double, animated: Bool) throws {
        var writes: [(value: Double, animated: Bool)] = []
        let source = Binding(get: { writes.last?.value ?? 1 }, set: { next, transaction in writes.append((next, transaction.animation != nil)) })
        let hand = try session(of: Edited(source), commit: .atEnd).begin()
        hand.set(3)
        let panel = try session(of: Edited(nestedIn: hand), commit: .atEnd).begin()
        [5, 3, 5].forEach { next in panel.binding.transaction(Transaction(animation: .default)).wrappedValue = next }
        #expect(hand.value == 5)
        panel.end(reverting: reverting)
        #expect(writes.isEmpty)
        hand.end()
        #expect(writes.map(\.value) == [written])
        #expect(writes.map(\.animated) == [animated])
    }

    @Test func aPanelTakenBackWhereItBeganStillLeavesTheEarlierTransaction() throws {
        var animations: [Bool] = []
        let source = Binding(get: { 1.0 }, set: { _, transaction in animations.append(transaction.animation != nil) })
        let hand = try session(of: Edited(source), commit: .atEnd).begin()
        hand.set(3)
        let panel = try session(of: Edited(nestedIn: hand)).begin()
        [5, 3].forEach { next in panel.binding.transaction(Transaction(animation: .default)).wrappedValue = next }
        panel.end(reverting: true)
        hand.end()
        #expect(animations == [false])
    }

    @Test(arguments: [(false, false, [6.0]), (true, false, []), (false, true, [])] as [(Bool, Bool, [Double])]) func oneRadialInvocationSettlesItsTargetOnlyOnce(
        cancelled: Bool, replaced: Bool, expected: [Double]
    ) throws {
        var writes: [Double] = []
        let value = try session(of: Edited(Binding(get: { writes.last ?? 4 }, set: { writes.append($0) })), commit: .atEnd)
        let axis = AdjustableAxis("Value", on: NumericScale(in: 0...10, step: 1))
        var revision = 1
        let invocation = RadialMenu<Int>.Invocation { _ in (revision, value, axis) }
        let changed = [0, 1].map { slot in invocation.adjust(slot) { current, scale in scale.neighbor(of: current, by: 1) } }
        #expect(changed == [true, true])
        #expect(writes.isEmpty)
        #expect(value.value == 6)
        revision = replaced ? 2 : 1
        let first = invocation.end(reverting: cancelled)
        let repeated = invocation.end(reverting: !cancelled)
        #expect(first == (cancelled || replaced ? .cancelled : .accepted))
        #expect(repeated == .alreadyEnded)
        #expect(!value.isActive)
        #expect(writes == expected)
    }

    @Test func aValueOfItsOwnStandsOverTheInheritedOneUntilItIsReset() {
        let own = Binding<Double?>(storing: nil)
        let field = EditSession(own).inheriting(4)
        #expect(field.isInherited)
        expectNoDifference([field.value, field.baseline], [4, 4])
        field.set(7)
        #expect(!field.isInherited)
        expectNoDifference([own.wrappedValue, field.value, field.baseline], [7, 7, 4])
        field.reset()
        expectNoDifference([own.wrappedValue, field.value], [nil, 4])
    }

    @Test func aPartReturnsToItsOwnPartOfTheInheritedValue() {
        let own = Binding<SIMD2<Double>?>(storing: nil)
        let pair = EditSession(own).inheriting(SIMD2(1, 2))
        pair.set(SIMD2(5, 6))
        pair.part(\.x).reset()
        expectNoDifference(own.wrappedValue, SIMD2(1, 6))
        pair.part(\.y).reset()
        expectNoDifference(own.wrappedValue, nil)
    }

    @Test func aValueWithoutAParentReturnsToTheOneItsOwnerNames() {
        let stored = Binding(storing: 9.0)
        let field = EditSession(stored).resetting(to: 3)
        #expect(!field.isInherited)
        field.reset()
        expectNoDifference(stored.wrappedValue, 3)
    }

    @Test func aResetBelongsToTheClaimAndRestoresOnlyItsPart() throws {
        let stored = Binding<SIMD2<Double>?>(storing: SIMD2(3, 6))
        let pair = EditSession(stored, commit: .atEnd).inheriting(SIMD2(1, 2))
        let first = try #require(pair.part(\.x).claim())
        first.reset()
        expectNoDifference(pair.value, SIMD2(1, 6))
        expectNoDifference(stored.wrappedValue, SIMD2(3, 6))
        first.end(reverting: true)
        first.reset()
        expectNoDifference(stored.wrappedValue, SIMD2(3, 6))
        let next = try #require(pair.claim())
        next.reset()
        #expect(next.isInherited)
        next.end()
        #expect(stored.wrappedValue == nil)
    }

    @Test func aProjectionCannotWriteThroughAnUnreadableValue() throws {
        let stored = Binding(storing: 8)
        var refusals: [Refusal] = []
        let field = try EditSession(stored).map(Refusal.halved, { part, _ throws(Refusal) in try Refusal.doubled(part) }, onRefusal: { refusals.append($0) })
        stored.wrappedValue = 7
        field.set(5)
        #expect(stored.wrappedValue == 7)
        expectNoDifference(refusals, [.odd(7)])
    }

    @Test func aRefusedValueLeavesTheOneBeforeItAndNamesItsFailure() throws {
        let stored = Binding(storing: 8)
        var refusals: [Refusal] = []
        func half() throws(Refusal) -> EditSession<Int> {
            try EditSession(stored).map(Refusal.halved, { next, _ throws(Refusal) -> Int in try Refusal.doubled(next) }, onRefusal: { refusal in refusals.append(refusal) })
        }
        let field = try half()
        field.set(3)
        field.set(-1)
        expectNoDifference([field.value, stored.wrappedValue], [3, 6])
        stored.wrappedValue = 5
        expectNoDifference(field.value, 4)
        expectNoDifference(refusals, [.negative(-1), .odd(5)])
        #expect(throws: Refusal.odd(5)) { try half() }
    }

    @Test(arguments: [(1.0, false), (5, false), (5, true)]) func anInheritedPairIsOverriddenOnlyByExplicitCommit(proposed: Double, reverts: Bool) async throws {
        var writes: [SIMD2<Double>?] = []
        let source = Binding<SIMD2<Double>?>(get: { writes.last ?? nil }, set: { pair in writes.append(pair) })
        var root: EditSession<SIMD2<Double>?>?
        let probe = EditedProbe(Edited(source)) { root = $0 }.editCommit(.atEnd).undoable("Point")
        try await Offscreen().withWindow(probe, size: CGSize(width: 100, height: 100)) { window in
            let undo = try #require(window.undoManager)
            let pair = try #require(root).map({ own in own ?? SIMD2(1, 2) }, { next, _ in next })
            let x = pair.part(\.x)
            x.begin().end()
            #expect(writes.isEmpty)
            #expect(!undo.canUndo)
            let hand = x.begin()
            hand.set(proposed)
            hand.set(proposed)
            let accepted = SIMD2(proposed, 2)
            #expect(pair.value == accepted)
            #expect(writes.isEmpty)
            hand.end(reverting: reverts)
            #expect(writes == (reverts ? [] : [accepted]))
            #expect(undo.canUndo == !reverts)
            undo.undo()
            #expect(source.wrappedValue == nil)
            #expect(!undo.canUndo)
            #expect(undo.canRedo == !reverts)
            undo.redo()
            #expect(writes == (reverts ? [] : [accepted, nil, accepted]))
        }
    }
}

@MainActor struct WholeNumberTests {
    @Test(arguments: [(41.6, 42), (300, 255), (-4, 0), (.infinity, 255), (.nan, 7)] as [(Double, UInt8)]) func aWholeNumberTakesTheNearestItCanHold(written: Double, held: UInt8) {
        @Binding(storing: 7) var value: UInt8
        $value.real.wrappedValue = written
        #expect(value == held)
    }
}

struct GradientStopTests {
    @Test(arguments: [([0, 0.2, 1], 0.6), ([0.4, 0.5], 0.75), ([], 0.5)] as [([Double], Double)]) func aNewStopLandsInTheWidestGap(locations: [Double], expected: Double) {
        #expect(ColorGradient(stops: locations.map { ColorGradient.Stop(color: .white, location: $0) }).openLocation == expected)
    }
}
