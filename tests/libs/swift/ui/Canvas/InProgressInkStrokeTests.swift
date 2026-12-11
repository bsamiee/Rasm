import CoreGraphics
import CustomDump
import Foundation
internal import Canvas
import PaperKit
import PencilKit
import TestSupport
import Testing

// --- [FIXTURES] ------------------------------------------------------------------------

private struct SeededGenerator: RandomNumberGenerator {
    private var state: UInt64

    init(seed: UInt64) {
        state = seed == 0 ? 0x9E37_79B9_7F4A_7C15 : seed
    }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

// --- [SUITE] ---------------------------------------------------------------------------

@Suite("In-Progress Ink Stroke")
struct InProgressInkStrokeTests {
    private func sample(_ x: CGFloat, _ y: CGFloat, at time: TimeInterval) -> PKStrokePoint {
        PKStrokePoint(
            location: CGPoint(x: x, y: y),
            timeOffset: time,
            size: CGSize(width: 1, height: 1),
            opacity: 1,
            force: 1,
            azimuth: 0,
            altitude: .pi / 2,
        )
    }

    @Test("FinitePoint and UnitInterval enforce domain invariants at construction")
    func valueGuardsRejectInvalidInputs() {
        let hasFinitePoint = FinitePoint(x: 12.5, y: -4) != nil
        let rejectsNaNX = FinitePoint(x: .nan, y: 0) == nil
        let rejectsInfY = FinitePoint(x: 0, y: .infinity) == nil
        #expect(hasFinitePoint)
        #expect(rejectsNaNX)
        #expect(rejectsInfY)

        expectNoDifference(UnitInterval(rawValue: 0), .zero)
        expectNoDifference(UnitInterval(rawValue: 1), .one)
        expectNoDifference(UnitInterval(rawValue: 0.42)?.rawValue, 0.42)
        let rejectsBelowZero = UnitInterval(rawValue: -0.01) == nil
        let rejectsAboveOne = UnitInterval(rawValue: 1.01) == nil
        let rejectsNaNUnit = UnitInterval(rawValue: .nan) == nil
        #expect(rejectsBelowZero)
        #expect(rejectsAboveOne)
        #expect(rejectsNaNUnit)

        let badTimePoint = PKStrokePoint(
            location: .zero,
            timeOffset: -0.1,
            size: CGSize(width: 2, height: 2),
            opacity: 1,
            force: 1,
            azimuth: 0,
            altitude: .pi / 2,
        )
        let rejectsBadTime = ValidatedStrokePoint(badTimePoint) == nil
        let acceptsValidPoint = ValidatedStrokePoint(sample(4, 5, at: 0.25)) != nil
        #expect(rejectsBadTime)
        #expect(acceptsValidPoint)
    }

    @Test("Empty input update removes predicted stroke tail and finish commits confirmed points")
    func emptyInputUpdateRemovesPredictedStrokeTail() {
        var rng = SeededGenerator(seed: 42)
        guard var stroke = InProgressInkStroke(ink: PKInk(.pen), creationDate: .testEpoch, using: &rng) else {
            Issue.record("Expected valid InProgressInkStroke")
            return
        }

        let actual = [sample(1, 2, at: 0), sample(3, 2, at: 0.1)]
        let predicted = sample(3, 4, at: 0.2)
        let didAppendPredicted = stroke.append(actual: actual, predicted: CollectionOfOne(predicted))
        #expect(didAppendPredicted)

        let confirmed = actual.map(\.location)
        guard let preview = stroke.preview else {
            Issue.record("Expected preview stroke after appending points")
            return
        }
        expectNoDifference(preview.path.map(\PKStrokePoint.location), confirmed + [predicted.location])

        let didRetract = stroke.append(actual: EmptyCollection<PKStrokePoint>())
        #expect(didRetract)
        guard let retracted = stroke.preview, let committed = stroke.finish() else {
            Issue.record("Expected retracted preview and committed stroke")
            return
        }
        expectNoDifference(retracted.path.map(\PKStrokePoint.location), confirmed)
        expectNoDifference(committed.path.map(\PKStrokePoint.location), confirmed)
        expectNoDifference(preview.id, retracted.id)
        expectNoDifference(retracted.id, committed.id)
    }

    @Test("Injectable RNG produces deterministic stroke randomSeed")
    func injectableRNGDeterminism() {
        var firstRNG = SeededGenerator(seed: 1_234_567)
        var secondRNG = SeededGenerator(seed: 1_234_567)
        var thirdRNG = SeededGenerator(seed: 7_654_321)

        guard var first = InProgressInkStroke(ink: PKInk(.pen), creationDate: .testEpoch, using: &firstRNG),
            var second = InProgressInkStroke(ink: PKInk(.pen), creationDate: .testEpoch, using: &secondRNG),
            var third = InProgressInkStroke(ink: PKInk(.pen), creationDate: .testEpoch, using: &thirdRNG)
        else {
            Issue.record("Expected valid InProgressInkStroke instances")
            return
        }

        _ = first.append(actual: CollectionOfOne(sample(10, 10, at: 0)))
        _ = second.append(actual: CollectionOfOne(sample(10, 10, at: 0)))
        _ = third.append(actual: CollectionOfOne(sample(10, 10, at: 0)))

        guard let committedFirst = first.finish(),
            let committedSecond = second.finish(),
            let committedThird = third.finish()
        else {
            Issue.record("Expected finished strokes")
            return
        }

        expectNoDifference(committedFirst.randomSeed, committedSecond.randomSeed)
        #expect(committedFirst.randomSeed != committedThird.randomSeed)
    }

    @Test("Non-finite or decreasing-time batch is rejected atomically without mutating stroke")
    func invalidBatchRejectedAtomically() {
        guard var stroke = InProgressInkStroke(ink: PKInk(.pen), creationDate: .testEpoch, randomSeed: 99) else {
            Issue.record("Expected valid InProgressInkStroke")
            return
        }
        let initial = [sample(0, 0, at: 0), sample(4, 4, at: 0.2)]
        let didAppendInitial = stroke.append(actual: initial)
        #expect(didAppendInitial)

        let badBatch = [sample(8, 8, at: 0.3), sample(10, 10, at: 0.1)]
        let didAppendBad = stroke.append(actual: badBatch)
        #expect(!didAppendBad)

        let crossBatchRegression = [sample(8, 8, at: 0.1), sample(10, 10, at: 0.3)]
        let didAppendRegressed = stroke.append(actual: crossBatchRegression)
        #expect(!didAppendRegressed)

        guard let committed = stroke.finish() else {
            Issue.record("Expected committed stroke")
            return
        }
        expectNoDifference(committed.path.map(\PKStrokePoint.location), initial.map(\.location))
        expectNoDifference(committed.randomSeed, 99)
    }
}
