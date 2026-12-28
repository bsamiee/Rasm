internal import Rendering
internal import Testing
internal import VectorLayout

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
    @Test func shapesOfOneOutlineShareItAndANodeLiesBeforeWhatIsInsideIt() throws {
        let mask = VectorGroup.Mask([.fill(triangle(size: 18), with: VectorPaint(), id: 2)])
        let inside: [VectorNode] = [.fill(triangle(size: 12), with: VectorPaint(), id: 3), .stroke(triangle(size: 18), with: VectorPaint(), width: 2, id: 4)]
        let nodes: [VectorNode] = [VectorNode(.group(VectorGroup(clip: triangle(size: 12), mask: mask), inside), id: 1), .fill(triangle(size: 12), with: VectorPaint(), id: 5)]
        let rows = nodes.reduce(into: VectorRows()) { rows, node in rows.append(node) }
        #expect(rows.paths.map(\.verb_count) == [5, 5])
        #expect(rows.nodes.map { node in [node.id, node.count] } == [[1, 3], [2, 0], [3, 0], [4, 0], [5, 0]])
        #expect(rows.groups.map(\.mask_count) == [1])
        let drawing = try VectorDrawing(nodes)
        #expect([1, 3, 5, 6].map { id in drawing.nodes(identifiedBy: id) } == [0..<4, 2..<3, 4..<5, nil])
    }

    @Test func aDrawingSaysWhereItDiffersFromTheOneBefore() throws {
        func drawing(size: Float, after previous: VectorDrawing? = nil) throws(RenderingError) -> VectorDrawing {
            try VectorDrawing([.fill(triangle(size: 90), with: VectorPaint()), .fill(triangle(size: size), with: VectorPaint())], after: previous)
        }
        let before = try drawing(size: 12)
        #expect(try drawing(size: 12, after: before).changed.isEmpty)
        #expect(try drawing(size: 13, after: before).changed.bounds == SIMD4(0, 0, 13, 13))
    }

    @Test(arguments: [
        (.line(SIMD2(4, 4), SIMD2(4, 4)), nil), (.line(SIMD2(10, 10), SIMD2(.infinity, 0)), "paths.points[1]"), (.quadratic(.zero, SIMD2(.nan, 0), SIMD2(20, 0)), "paths.points[1]"),
        (.cubic(.zero, SIMD2(0, 80), SIMD2(80, .nan), SIMD2(80, 0)), "paths.points[2]")
    ] as [(VectorSegment, String?)]) func aPointThatIsNoNumberIsRefusedAtItsPlace(segment: VectorSegment, place: String?) { #expect(refusedPlace(of: segment) == place) }
}
