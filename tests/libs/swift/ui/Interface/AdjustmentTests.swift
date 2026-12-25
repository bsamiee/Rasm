internal import Color
internal import Foundation
internal import PropertyBased
internal import SwiftUI
internal import Testing

@testable internal import Interface

// --- [TESTS] ---------------------------------------------------------------------------

struct NumericScaleTests {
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
        #expect(Set(NumericScale().marks(around: 1e300, within: 3).map(\.value)) == [1e300])
        #expect(NumericScale(in: 0...10, step: 1).marks(around: 5, within: 1).map(\.value) == [4, 5, 6])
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

    @Test(arguments: [(-0.3, 0.0), (0.6, 1), (4.3, 4.5), (4.9, 4.5), (4.96, 5)]) func aNeutralValueDrawsInWhatComesNearAndIsAStop(value: Double, expected: Double) {
        #expect(NumericScale(in: -10...10, step: 1, neutral: value < 4 ? 0 : 4.5, neutralReach: 0.45).snap(value) == expected)
    }

    @Test func aNarrowedScaleKeepsTheStopsOfTheWholeOne() {
        let scale = NumericScale(in: 0...10, step: 3).restricted(to: 2...8)
        #expect(scale.ticks(fitting: 10) == [3, 6])
        #expect(scale.snap(10) == 6)
        #expect(scale.advance(6, by: 1) == 6)
        #expect(scale.advance(3, by: -1) == 3)
        #expect(NumericScale(in: 0...10).restricted(to: 12...20).range == 10...10)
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
        #expect(scale.resting(at: 2.347, from: 2, isFine: true) == 2.35)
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

    private func adjustment(_ parts: [AdjustableAxis], _ pointer: AdjustmentPointer, layoutDirection: LayoutDirection = .leftToRight) -> Adjustment {
        Adjustment(parts, pointer: pointer, theme: Theme(), size: CGSize(width: 100, height: 100), layoutDirection: layoutDirection, thumbRadius: 5)
    }

    private func drag(_ adjustment: Adjustment, _ values: SIMD2<Double>, from start: CGFloat, to end: CGFloat, modifiers: EventModifiers = []) -> SIMD2<Double> {
        var drag = Drag(configuration: Drag.Configuration(minimumDistance: 0))
        let (first, last) = (CGPoint(x: start, y: 50), CGPoint(x: end, y: 50))
        let events: [Drag.Event] = [.began(location: first, timestamp: 0, modifiers: modifiers), .changed(location: last, timestamp: 1, modifiers: modifiers)]
        let samples = events.compactMap { event in drag.receive(event)?.sample }
        return samples.reduce((hold: adjustment.hold(at: first, values: values), values: values)) { held, sample in adjustment.move(held.hold, with: sample, values: held.values) }.values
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

    @Test func aRulerFollowsTheHandAndALabelCountsWithIt() {
        #expect(drag(adjustment([steps], .steps(every: 10)), SIMD2(50, 0), from: 40, to: 60).x == 52)
        #expect(drag(adjustment([steps], .steps(every: 10, movesScale: true)), SIMD2(50, 0), from: 40, to: 60).x == 48)
        #expect(drag(adjustment([steps], .steps(every: 10), layoutDirection: .rightToLeft), SIMD2(50, 0), from: 40, to: 60).x == 48)
        #expect(drag(adjustment([steps], .steps(every: 10)), SIMD2(50, 0), from: 40, to: 50, modifiers: .option).x == 50.1)
    }

    @Test func aPressMovesTheNearestThumbOfARange() {
        let range = adjustment([steps, steps], .position())
        #expect(drag(range, SIMD2(20, 80), from: 30, to: 30) == SIMD2(30, 80))
        #expect(drag(range, SIMD2(20, 80), from: 90, to: 90) == SIMD2(20, 90))
    }

    @Test func thumbsAtOnePlacePartInTheDirectionOfTheDrag() {
        let range = adjustment([steps, steps], .position())
        #expect(drag(range, SIMD2(50, 50), from: 50, to: 70) == SIMD2(50, 70))
        #expect(drag(range, SIMD2(50, 50), from: 50, to: 30) == SIMD2(30, 50))
    }

    @Test func aRangeKeepsItsLeastSpan() {
        #expect(SIMD2(20.0, 80.0).limits(on: NumericScale(in: 0...100, step: 1), leastSpan: 10) == [0...70, 30...100])
        #expect(SIMD2(20.0, 80.0).limits(on: NumericScale(in: 0...100, step: 1), leastSpan: .nan) == [0...80, 20...100])
    }

    // --- [KEYS]

    @Test func arrowsMoveTheirOwnAxisAndEndGoesToTheLimit() {
        let (line, plane) = (adjustment([steps], .position()), adjustment([steps, steps.along(.vertical)], .position()))
        #expect(line.press(.up, factor: 1, only: nil, values: SIMD2(50, 0)) == SIMD2(51, 0))
        #expect(line.press(.end, factor: 1, only: nil, values: SIMD2(50, 0)) == SIMD2(100, 0))
        #expect(plane.press(.up, factor: 1, only: nil, values: SIMD2(50, 50)) == SIMD2(50, 51))
        #expect(plane.press(.left, factor: 10, only: nil, values: SIMD2(50, 50)) == SIMD2(40, 50))
    }
}

@MainActor struct EditTests {
    @MainActor private final class Store {
        var value = 1.0
        var binding: Binding<Double> { Binding(get: { self.value }, set: { self.value = $0 }) }
    }

    @Test func aCancelledEditGivesBackWhereItBegan() {
        let store = Store()
        var edit = Edit(of: store.binding, commit: .continuously)
        edit.write(5)
        #expect(store.value == 5)
        edit.end(reverting: true)
        #expect(store.value == 1)
    }

    @Test func anEditThatCommitsAtItsEndWritesOnce() {
        let store = Store()
        var edit = Edit(of: store.binding, commit: .atEnd)
        edit.write(5)
        #expect(store.value == 1)
        #expect(edit.value == 5)
        edit.end(reverting: false)
        #expect(store.value == 5)
    }

    @Test func aChangeMadeElsewhereWinsOverTheEdit() {
        let store = Store()
        var edit = Edit(of: store.binding, commit: .continuously)
        edit.write(5)
        store.value = 9
        edit.write(6)
        #expect(store.value == 9)
        #expect(edit.end(reverting: true) == nil)
        #expect(store.value == 9)
    }

    @Test func anEditIsUndoneInOneStepAndDoneAgain() throws {
        let (store, manager) = (Store(), UndoManager())
        var edit = Edit(of: store.binding, commit: .continuously)
        edit.write(5)
        edit.write(7)
        let previous = try #require(edit.end(reverting: false))
        manager.registerUndo(to: previous, in: store.binding, named: "Change Value")
        #expect(manager.undoActionName == "Change Value")
        manager.undo()
        #expect(store.value == 1)
        manager.redo()
        #expect(store.value == 7)
        manager.undo()
        #expect(store.value == 1)
    }

    @Test func aValueSetDuringAnEditLeavesTheEditToTheHandThatHoldsIt() {
        let store = Store()
        var edit: Edit<Double>?
        let session = EditSession<Double>(
            read: { (edit?.value ?? store.value, edit?.origin) }, begin: { edit = Edit(of: store.binding, commit: .continuously) }, write: { edit?.write($0) },
            finish: { reverting in edit.take()?.end(reverting: reverting) })
        session.begin()
        session.set(7)
        session.write(8)
        #expect(store.value == 8)
        session.end(reverting: true)
        #expect(store.value == 1)
        session.set(3)
        #expect(store.value == 3)
        #expect(!session.isActive)
    }

    @Test func anEditThatChangesNothingLeavesNoStep() {
        let store = Store()
        var edit = Edit(of: store.binding, commit: .continuously)
        edit.write(5)
        edit.write(1)
        #expect(edit.end(reverting: false) == nil)
    }
}

@MainActor struct WholeNumberTests {
    @MainActor private final class Store {
        var value: UInt8 = 7
        var binding: Binding<UInt8> { Binding(get: { self.value }, set: { self.value = $0 }) }
    }

    @Test(arguments: [(41.6, 42), (300, 255), (-4, 0), (.infinity, 255), (.nan, 7)] as [(Double, UInt8)]) func aWholeNumberTakesTheNearestItCanHold(written: Double, held: UInt8) {
        let store = Store()
        store.binding.real.wrappedValue = written
        #expect(store.value == held)
    }
}

struct GradientStopTests {
    @Test(arguments: [([0, 0.2, 1], 0.6), ([0.4, 0.5], 0.75), ([], 0.5)] as [([Double], Double)]) func aNewStopLandsInTheWidestGap(locations: [Double], expected: Double) {
        #expect(ColorGradient(stops: locations.map { ColorGradient.Stop(color: .white, location: $0) }).openLocation == expected)
    }
}
