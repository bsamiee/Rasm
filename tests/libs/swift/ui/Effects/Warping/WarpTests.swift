internal import Rendering
internal import SwiftUI
internal import Testing

@testable internal import Effects

// --- [TESTS] ---------------------------------------------------------------------------

struct WarpTests {
    @Test(arguments: Warp.Lattice.Nodes.allCases) func aLatticeCountsCellsBetweenNodes(_ nodes: Warp.Lattice.Nodes) throws {
        var lattice = try Warp.Lattice.resting(columns: 65, rows: 65)
        lattice.nodes = nodes
        #expect(lattice.points.count == 4_225)
        #expect(lattice.points.first == .zero)
        let quarter = lattice.points[32 * 65 + 16]
        #expect(quarter == SIMD2(0.25, 0.5))
        #expect(lattice.points.last == .one)
        let maps = lattice.maps(in: EffectFrame(size: CGSize(width: 64, height: 64)))
        try #require(maps.count == 1)
        #expect(maps[0].refusal == nil)
    }

    @Test(arguments: [(66, 65, "points"), (Int.max, 2, "columns"), (2, Int.max, "points")]) func aLatticeRefusesOversizedDimensionsBeforeGeneratingPoints(columns: Int, rows: Int, place: String) {
        let error = #expect(throws: RenderingError.self) { try Warp.Lattice.resting(columns: columns, rows: rows) }
        #expect(error?.refusal?.place == place)
    }

    @Test func aSheetCannotSkipAnEmptyInteriorCurve() {
        let row = Path { path in
            path.move(to: .zero)
            path.addLine(to: CGPoint(x: 10, y: 0))
        }
        let end = row.offsetBy(dx: 0, dy: 10)
        let error = #expect(throws: RenderingError.self) { try Warp.Lattice.sheet(through: [row, Path(), end], drawnIn: CGSize(width: 10, height: 10)) }
        #expect(error?.refusal?.reason == .unfit)
        #expect(error?.refusal?.place == "curves[1]")
        #expect(throws: RenderingError.unmet(.parameters)) { try Warp.Lattice.sheet(through: [row, end], drawnIn: .zero) }
    }
}
