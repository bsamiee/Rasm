import CoreGraphics
import CustomDump
import Foundation
import Graphics
import PaperKit
import PencilKit
import TestSupport
import Testing

// --- [HELPERS] -------------------------------------------------------------------------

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
        #expect(FinitePoint(x: 12.5, y: -4) != nil)
        #expect(FinitePoint(x: .nan, y: 0) == nil)
        #expect(FinitePoint(x: 0, y: .infinity) == nil)

        #expect(UnitInterval(rawValue: 0) == .zero)
        #expect(UnitInterval(rawValue: 1) == .one)
        #expect(UnitInterval(rawValue: 0.42)?.rawValue == 0.42)
        #expect(UnitInterval(rawValue: -0.01) == nil)
        #expect(UnitInterval(rawValue: 1.01) == nil)
        #expect(UnitInterval(rawValue: .nan) == nil)

        let badTimePoint = PKStrokePoint(
            location: .zero,
            timeOffset: -0.1,
            size: CGSize(width: 2, height: 2),
            opacity: 1,
            force: 1,
            azimuth: 0,
            altitude: .pi / 2,
        )
        #expect(ValidatedStrokePoint(badTimePoint) == nil)
        #expect(ValidatedStrokePoint(sample(4, 5, at: 0.25)) != nil)
    }

    @Test("Empty input update removes predicted stroke tail and finish commits confirmed points")
    func emptyInputUpdateRemovesPredictedStrokeTail() throws {
        var rng = SeededGenerator(seed: 42)
        var stroke = try #require(InProgressInkStroke(ink: PKInk(.pen), creationDate: .testEpoch, using: &rng))

        let actual = [sample(1, 2, at: 0), sample(3, 2, at: 0.1)]
        let predicted = sample(3, 4, at: 0.2)
        #expect(stroke.append(actual: actual, predicted: CollectionOfOne(predicted)))

        let confirmed = actual.map(\.location)
        let preview = stroke.preview
        expectNoDifference(preview?.path.map(\.location), confirmed + [predicted.location])

        #expect(stroke.append(actual: EmptyCollection<PKStrokePoint>()))
        let retracted = stroke.preview
        let committed = stroke.finish()
        expectNoDifference(retracted?.path.map(\.location), confirmed)
        expectNoDifference(committed?.path.map(\.location), confirmed)
        expectNoDifference(preview?.id, retracted?.id)
        expectNoDifference(retracted?.id, committed?.id)
    }

    @Test("Injectable RNG produces deterministic stroke randomSeed")
    func injectableRNGDeterminism() throws {
        var firstRNG = SeededGenerator(seed: 1_234_567)
        var secondRNG = SeededGenerator(seed: 1_234_567)
        var thirdRNG = SeededGenerator(seed: 7_654_321)

        var first = try #require(InProgressInkStroke(ink: PKInk(.pen), creationDate: .testEpoch, using: &firstRNG))
        var second = try #require(InProgressInkStroke(ink: PKInk(.pen), creationDate: .testEpoch, using: &secondRNG))
        var third = try #require(InProgressInkStroke(ink: PKInk(.pen), creationDate: .testEpoch, using: &thirdRNG))

        _ = first.append(actual: CollectionOfOne(sample(10, 10, at: 0)))
        _ = second.append(actual: CollectionOfOne(sample(10, 10, at: 0)))
        _ = third.append(actual: CollectionOfOne(sample(10, 10, at: 0)))

        let committedFirst = try #require(first.finish())
        let committedSecond = try #require(second.finish())
        let committedThird = try #require(third.finish())

        expectNoDifference(committedFirst.randomSeed, committedSecond.randomSeed)
        #expect(committedFirst.randomSeed != committedThird.randomSeed)
    }

    @Test("Non-finite or decreasing-time batch is rejected atomically without mutating stroke")
    func invalidBatchRejectedAtomically() throws {
        var stroke = try #require(InProgressInkStroke(ink: PKInk(.pen), creationDate: .testEpoch, randomSeed: 99))
        let initial = [sample(0, 0, at: 0), sample(4, 4, at: 0.2)]
        #expect(stroke.append(actual: initial))

        let badBatch = [sample(8, 8, at: 0.3), sample(10, 10, at: 0.1)]
        #expect(!stroke.append(actual: badBatch))

        let committed = try #require(stroke.finish())
        expectNoDifference(committed.path.map(\.location), initial.map(\.location))
        expectNoDifference(committed.randomSeed, 99)
    }
}
