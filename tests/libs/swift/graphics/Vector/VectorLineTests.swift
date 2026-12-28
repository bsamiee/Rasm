internal import Testing
internal import simd

@testable internal import Vector

// --- [TESTS] ---------------------------------------------------------------------------

struct VectorLineTests {
    private static let bent = [VectorLine.Point(SIMD2(0, 0), width: 1), VectorLine.Point(SIMD2(0, 0), width: 1), VectorLine.Point(SIMD2(30, 0), width: 3), VectorLine.Point(SIMD2(30, 10), width: 1)]

    private static func line(shown: Float) -> VectorLine { VectorLine(bent, stroke: VectorStroke(width: 2), color: .one, shown: shown) }

    @Test(arguments: [(1, SIMD2(30, 10), 40, 1), (0.375, SIMD2(15, 0), 15, 2), (0.875, SIMD2(30, 5), 35, 2)] as [(Float, SIMD2<Float>, Float, Float)]) func aLineShownInPartEndsAtThatShareOfItsLength(
        shown: Float, end: SIMD2<Float>, length: Float, width: Float
    ) throws {
        let last = try #require(Self.line(shown: shown).stations.last)
        #expect(simd_distance(last.point.place, end) < 1e-4)
        #expect(abs(last.distance - length) < 1e-4)
        #expect(abs(last.point.width - width) < 1e-4)
    }

    @Test func aLineNotYetShownHasNoPart() { #expect(Self.line(shown: 0).stations.isEmpty) }
}
