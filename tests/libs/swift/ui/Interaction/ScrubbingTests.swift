internal import CustomDump
internal import Interaction
internal import SwiftUI
internal import Testing

// --- [OPERATIONS] ----------------------------------------------------------------------

@Suite
struct ScrubbingTests {
    @Test
    func numericScaleValidatesBoundsDetentsSnappingAndTicks() throws {
        expectNoDifference(NumericScale(in: 10...10), nil)
        expectNoDifference(NumericScale(bounds: .unbounded, step: 0), nil)
        expectNoDifference(NumericScale(in: 0...10, step: 1, neutralDetent: .init(value: 20)), nil)

        let detent = try #require(NumericScale.NeutralDetent(value: 0, snapTolerance: 0.4))
        let bounded = try #require(NumericScale(in: -10...10, step: 1, snaps: true, neutralDetent: detent))

        expectNoDifference(bounded.clamp(-25), -10)
        expectNoDifference(bounded.clamp(.nan), -10)
        expectNoDifference(bounded.snap(0.35), 0)
        expectNoDifference(bounded.snap(2.5, moving: .minus), 2)
        expectNoDifference(bounded.snap(2.5, moving: .plus), 3)
        expectNoDifference(bounded.fraction(0), 0.5)
        expectNoDifference(bounded.value(atFraction: 0.5), 0)
        expectNoDifference(bounded.displayTicks.count, 21)

        let unbounded = try #require(NumericScale(bounds: .unbounded, step: 5, snaps: true))
        expectNoDifference(unbounded.advance(10, steps: 2, scaleMultiplier: 10), 110)
        expectNoDifference(unbounded.dragged(from: 10, by: 2.6), 25)

        let fine = ScrubPrecision.fine.multiplier
        expectNoDifference(bounded.advance(2, steps: 1, scaleMultiplier: fine), 2.1)
        expectNoDifference(bounded.advance(2, steps: -1, scaleMultiplier: fine), 1.9)
        expectNoDifference(bounded.advance(2.125, steps: 10, scaleMultiplier: fine), 3.125)
        expectNoDifference(bounded.advance(9.95, steps: 1, scaleMultiplier: fine), 10)
        expectNoDifference(bounded.advance(-9.95, steps: -1, scaleMultiplier: fine), -10)
        expectNoDifference(bounded.advance(2.1, steps: 1), 3)
        expectNoDifference(bounded.advance(2.1, steps: -1), 2)
        expectNoDifference(unbounded.advance(10, steps: 1, scaleMultiplier: fine), 10.5)
        expectNoDifference(unbounded.advance(10, steps: 1, scaleMultiplier: -fine), 9.5)
        expectNoDifference(unbounded.advance(10.5, steps: 1), 15)

        expectNoDifference(bounded.dragged(from: 2, by: 0.2, precision: .fine), 2.2)
        expectNoDifference(bounded.dragged(from: 2, by: 0.2), 2)
        let wheel = try #require(unbounded.scrolled(value: 10, cursor: 12, by: 0.1, isPrecise: true, precision: .fine))
        expectNoDifference(wheel.value, 10.5)
        expectNoDifference(wheel.cursor, 10.5)
    }

    @Test
    func valueScrubbingMathAndSessionHandlePrecisionRTLAndRevert() {
        let coarse = ValueScrubbingMath.signedStepDelta(
            translation: CGSize(width: 32, height: 0),
            axis: .horizontal,
            pointsPerStep: 16,
            layoutDirection: .leftToRight,
            modifiers: [.shift],
        )
        expectNoDifference(coarse, 20)

        let rtlFine = ValueScrubbingMath.signedStepDelta(
            translation: CGSize(width: 32, height: 0),
            axis: .horizontal,
            pointsPerStep: 16,
            layoutDirection: .rightToLeft,
            modifiers: [.option],
        )
        expectNoDifference(rtlFine, -0.2)

        let keyRight = ValueScrubbingMath.keyboardDelta(
            key: .rightArrow,
            modifiers: [.shift],
            axes: [.horizontal, .vertical],
            layoutDirection: .rightToLeft,
        )
        expectNoDifference(keyRight?.x, -10)
        expectNoDifference(keyRight?.y, 0)

        let ignoredShortcut = ValueScrubbingMath.keyboardDelta(
            key: .rightArrow,
            modifiers: [.command],
            axes: [.horizontal],
            layoutDirection: .leftToRight,
        )
        let isIgnored = ignoredShortcut == nil
        #expect(isIgnored)

        var session = ScrubSession(origin: 42.0)
        expectNoDifference(session.update(99.0), 99.0)
        expectNoDifference(session.revert(), 42.0)
    }

    @MainActor
    @Test
    func editableFieldUsesTypedIDAndOptimisticCommit() {
        struct FieldID: Hashable {
            let row: Int
            let column: String
        }

        var store: [FieldID: String] = [FieldID(row: 1, column: "name"): "Initial"]
        let field = EditableField(
            id: FieldID(row: 1, column: "name"),
            read: { id in store[id] },
            commit: { id, expected, proposed, _ in
                guard store[id] == expected else { return store[id] }
                store[id] = proposed
                return proposed
            },
        )

        expectNoDifference(field.value, "Initial")
        expectNoDifference(field.commit("Updated", replacing: "Initial"), "Updated")
        expectNoDifference(field.value, "Updated")
        expectNoDifference(field.commit("Stale", replacing: "Initial"), "Updated")
        expectNoDifference(field.value, "Updated")

        let binding = field.binding(fallback: "")
        expectNoDifference(binding.wrappedValue, "Updated")
        binding.wrappedValue = "ViaBinding"
        expectNoDifference(field.value, "ViaBinding")
    }
}
