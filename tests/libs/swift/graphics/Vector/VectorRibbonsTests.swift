internal import CustomDump
internal import Rendering
internal import Testing
internal import VectorLayout

@testable internal import Vector

// --- [FIXTURES] ------------------------------------------------------------------------

private let sketched = VectorRibbons.Stroke(width: 2, style: VectorStrokeStyle(start: vector_end(cap: .round, arrow: SIMD2(4, 8)), end: vector_end(cap: .round, arrow: SIMD2(4, 8))), sketch: .pencil)

private func ribbons(_ strokes: [VectorRibbons.Stroke], gathers: Bool) -> VectorRibbons {
    VectorRibbons(
        strokes: strokes, joined: VectorRibbons.Joined(paths: .array([UInt32]()), joints: .array([UInt32]()), distances: .array([Float]())), view: vector_ribbon_view(over: SIMD2(64, 64)),
        gathers: gathers)
}

private func spans(_ draws: [[vector_ribbon_range]]?) -> [[SIMD2<UInt32>]]? { draws.map { draws in draws.map { draw in draw.map { range in SIMD2(range.ribbon, range.first_group) } } } }

// --- [TESTS] ---------------------------------------------------------------------------

struct VectorRibbonsTests {
    @Test(arguments: [0, 9]) func aRibbonPastTheGroupsOfOneDrawTakesADrawForEachOfItsLayers(first: Int) {
        let rows: [(pieces: Int, stroke: Int, beneath: Int?)] = [(1, 0, nil), (1, 0, nil), (65_535, 1, 0), (1, 0, nil)]
        let long = UInt32(first + 2)
        let expected: [[SIMD2<UInt32>]] =
            [[SIMD2(UInt32(first), 0), SIMD2(UInt32(first + 1), 0)]] + (0..<6).map { layer in [SIMD2(long, 1_025 * layer), SIMD2(long, 1_025 * layer + 1_024)] } + [[SIMD2(UInt32(first + 3), 0)]]
        let draws = ribbons([VectorRibbons.Stroke(width: 2), sketched], gathers: true).ranges(of: first..<(first + rows.count)) { row in rows[row - first] }
        expectNoDifference(spans(draws), expected)
    }

    @Test func anEmptyRibbonLeavesTheDrawAroundItWhole() {
        let rows: [(pieces: Int, stroke: Int, beneath: Int?)] = [(1, 0, nil), (-3, 7, nil), (1, 0, nil)]
        let draws = ribbons([VectorRibbons.Stroke(width: 2)], gathers: false).ranges(of: 1..<4) { row in rows[row - 1] }
        expectNoDifference(spans(draws), [[SIMD2(1, 0), SIMD2(3, 0)]])
    }

    @Test(arguments: [(10_878, true), (10_879, false)]) func aRibbonOfSixLayersFitsOneDrawToItsLastWholeGroup(pieces: Int, fits: Bool) {
        let draws = ribbons([VectorRibbons.Stroke(width: 2), sketched], gathers: true).ranges(of: 0..<1) { _ in (pieces: pieces, stroke: 1, beneath: 0) }
        #expect((draws == nil) == fits)
    }

    @Test func roomForCountedRibbonsHoldsAsManyLongOnesAsTheirPiecesAllow() {
        let room = VectorRibbons.Layers([sketched], beneath: [sketched], gathers: true).room(for: 4, holding: 65_538)
        #expect(room.draws == 29)
        #expect(room.ranges == 30)
    }
}
