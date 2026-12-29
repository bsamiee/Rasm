internal import Rendering
internal import Testing

@testable internal import Vector

// --- [FIXTURES] ------------------------------------------------------------------------

private func triangle(size: Float) -> VectorPath { VectorPath([.line(.zero, SIMD2(size, 0)), .line(SIMD2(size, 0), SIMD2(size / 2, size)), .line(SIMD2(size / 2, size), .zero)]) }

private func refusedPlace(of segment: VectorSegment) -> String? {
    do throws(RenderingError) {
        _ = try VectorDrawing([.fill(VectorPath([segment]), with: VectorPaint())])
        return nil
    } catch { return error.refusal?.place ?? "\(error)" }
}

// --- [TESTS] ---------------------------------------------------------------------------

struct VectorDrawingTests {
    @Test func copiesOfAnOutlineStoreItOnce() {
        let nodes: [VectorNode] = [
            .fill(triangle(size: 12), with: VectorPaint()), .stroke(triangle(size: 18), with: VectorPaint(), width: 2), .fill(triangle(size: 18), with: VectorPaint()),
            .fill(triangle(size: 12), with: VectorPaint())
        ]
        let rows = nodes.reduce(into: VectorRows()) { rows, node in rows.append(node) }
        #expect(rows.nodes.count == 4)
        #expect(rows.paths.count == 2)
        #expect(rows.points.count == 8)
    }

    @Test(
        arguments: [
            (.line(SIMD2(4, 4), SIMD2(4, 4)), nil), (.line(SIMD2(10, 10), SIMD2(.infinity, 0)), "paths.points[1]"), (.quadratic(.zero, SIMD2(.nan, 0), SIMD2(20, 0)), "paths.points[1]"),
            (.cubic(.zero, SIMD2(0, 80), SIMD2(80, .nan), SIMD2(80, 0)), "paths.points[2]")
        ] as [(VectorSegment, String?)]) func aPointThatIsNoNumberIsRefusedAtItsPlace(segment: VectorSegment, place: String?)
    { #expect(refusedPlace(of: segment) == place) }
}
