import CoreGraphics
import EffectsLayout
import Rendering
import SwiftUI
import Testing
import simd

@testable import Effects

// --- [TESTS] ---------------------------------------------------------------------------

struct PathOutlineTests {
    private static let frame = EffectFrame(size: CGSize(width: 200, height: 100))

    @Test func aRoundPathIsAsRoundBetweenItsCornersAsOnThem() throws {
        let circle = PathOutline(Path(ellipseIn: CGRect(x: 10, y: 10, width: 80, height: 80)))
        let sides = try #require(circle.edges(in: Self.frame).first).sides
        let apexes = zip(sides, sides.dropFirst()).map { from, to in
            let chord = to.corner - from.corner
            return (from.corner + to.corner) / 2 + SIMD2(chord.y, -chord.x) * (from.bulge / 2)
        }
        let farthest = (sides.map(\.corner) + apexes).map { place in abs(simd_distance(place, SIMD2(50, 50)) - 40) }.max() ?? .infinity
        #expect(sides.count > 4)
        #expect(farthest < 0.05)
    }

    @Test func aHoleStaysWithItsLetterAndTheNextLetterIsARegionOfItsOwn() {
        let letters = Path { path in
            path.addRect(CGRect(x: 0, y: 0, width: 40, height: 40))
            path.addLines([CGPoint(x: 10, y: 10), CGPoint(x: 10, y: 30), CGPoint(x: 30, y: 30), CGPoint(x: 30, y: 10)])
            path.closeSubpath()
            path.addRect(CGRect(x: 60, y: 0, width: 20, height: 40))
        }
        let edges = PathOutline(letters, drawnIn: CGSize(width: 100, height: 50)).edges(in: Self.frame)
        let opened = edges.map { edge in edge.sides.count(where: { side in side.opens > 0 }) }
        #expect(opened.sorted() == [1, 2])
        #expect(edges.map { edge in edge.regions[0].rectangle }.contains(SIMD4(120, 0, 40, 80)))
    }

    @Test func rowsPointAtTheirSidesWhateverLiesBetween() {
        let edge = LayerOutline.path(Path(CGRect(x: 0, y: 0, width: 10, height: 10))).edge(in: Self.frame)
        let rows = edge.rows(after: RecordRows(bytes: Data(count: 20)), followedBy: RecordRows(bytes: Data(count: 12))).bytes
        let region = rows.dropFirst(20).withUnsafeBytes { bytes in unsafe bytes.loadUnaligned(as: effect_layer_region.self) }
        let first = rows.dropFirst(Int(region.first_side) * MemoryLayout<effect_layer_side>.stride).withUnsafeBytes { bytes in unsafe bytes.loadUnaligned(as: effect_layer_side.self) }
        #expect(first.opens == 1)
        #expect(rows.count == (Int(region.first_side) + Int(region.sides)) * MemoryLayout<effect_layer_side>.stride)
    }
}
