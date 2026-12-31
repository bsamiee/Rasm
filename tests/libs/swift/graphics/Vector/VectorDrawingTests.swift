internal import CustomDump
internal import Rendering
internal import Testing
internal import VectorLayout

@testable internal import Vector

// --- [FIXTURES] ------------------------------------------------------------------------

private func triangle(size: Float) -> VectorPath { VectorPath([.line(.zero, SIMD2(size, 0)), .line(SIMD2(size, 0), SIMD2(size / 2, size)), .line(SIMD2(size / 2, size), .zero)]) }
private func leaf(_ size: Float, id: UInt32 = 0) -> VectorNode { .fill(triangle(size: size), with: VectorPaint(), id: id) }

private func arc(weight: Float, seed: UInt32 = 0) -> VectorNode {
    var path = VectorPath()
    path.move(to: SIMD2(10, 0))
    path.addConic(to: SIMD2(0, 10), control: SIMD2(10, 10), weight: weight)
    path.seed = seed
    return .fill(path, with: VectorPaint())
}

private func change(_ bounds: SIMD4<Float>, margin: Float = 0, viewportMargin: Float = 0) -> vector_change { vector_change(bounds: bounds, margin: margin, viewport_margin: viewportMargin) }

private func refusedPlace(drawing node: VectorNode) -> String? {
    do throws(RenderingError) {
        _ = try VectorDrawing([node])
        return nil
    } catch { return error.refusal?.place ?? "\(error)" }
}

// --- [TESTS] ---------------------------------------------------------------------------

struct VectorDrawingTests {

    // --- [ROWS]

    @Test func copiesOfAnOutlineStoreItOnce() throws {
        let rows = try VectorRows([leaf(12), .stroke(triangle(size: 18), with: VectorPaint(), width: 2), leaf(18), leaf(12)])
        #expect(rows.nodes.count == 4)
        #expect(rows.paths.count == 2)
        #expect(rows.paths.flatMap(\.points).count == 8)
    }

    @Test func outlinesApartInTheirSeedOrAConicWeightAloneAreStoredApart() throws {
        let rows = try VectorRows([arc(weight: 0.5), arc(weight: 0.5), arc(weight: 0.25), arc(weight: 0.5, seed: 1)])
        #expect(rows.paths.count == 3)
    }

    @Test(
        arguments: [
            (.line(SIMD2(4, 4), SIMD2(4, 4)), nil), (.line(SIMD2(10, 10), SIMD2(.infinity, 0)), "paths.points[1]"), (.quadratic(.zero, SIMD2(.nan, 0), SIMD2(20, 0)), "paths.points[1]"),
            (.cubic(.zero, SIMD2(0, 80), SIMD2(80, .nan), SIMD2(80, 0)), "paths.points[2]")
        ] as [(VectorSegment, String?)]) func aPointThatIsNoNumberIsRefusedAtItsPlace(segment: VectorSegment, place: String?)
    { #expect(refusedPlace(drawing: .fill(VectorPath([segment]), with: VectorPaint())) == place) }

    @Test(arguments: [(65_536, nil), (65_537, "strokes.dash_count[0]")] as [(Int, String?)]) func aStrokeTakesDashesUpToItsLimit(count: Int, place: String?) {
        let style = VectorStrokeStyle(dashes: Array(repeating: 1, count: count))
        #expect(refusedPlace(drawing: .stroke(triangle(size: 12), with: VectorPaint(), width: 2, style: style)) == place)
    }

    // --- [NAMES]

    @Test func aNameFindsTheFirstNodeThatHoldsItWithAllThatIsInside() throws {
        let group = VectorGroup(clip: triangle(size: 20), mask: VectorGroup.Mask([leaf(8, id: 2)]))
        let drawing = try VectorDrawing([VectorNode(.group(group, [leaf(10, id: 3), leaf(12, id: 4)]), id: 1), leaf(6, id: 5), leaf(9, id: 3)])
        expectNoDifference((1...6).map(drawing.nodes(identifiedBy:)), [0..<4, 1..<2, 2..<3, 3..<4, 4..<5, nil])
    }

    // --- [DAMAGE]

    @Test func onlyTheShapeThatGrewIsDrawnAgain() throws {
        let first = try VectorDrawing([leaf(90), leaf(12)])
        #expect(try VectorDrawing([leaf(90), leaf(12)], after: first).changed.isEmpty)
        expectNoDifference(try VectorDrawing([leaf(90), leaf(13)], after: first).changed.bounds, SIMD4(0, 0, 13, 13))
    }

    @Test func anEmptyChangeAddsNeitherItsPlaceNorItsMarginsToAnother() {
        let (empty, drawn) = (change(SIMD4(39, 39, 38, 38), margin: 50, viewportMargin: 2), change(SIMD4(10, 12, 18, 20), margin: 3, viewportMargin: 0.25))
        [empty.union(drawn), drawn.union(empty)].forEach { joined in
            #expect(joined.bounds == drawn.bounds)
            #expect(joined.margin == drawn.margin)
            #expect(joined.viewport_margin == drawn.viewport_margin)
        }
    }

    // --- [CROPS]

    @Test func aCropOfACropMovesItsOriginAndPlaceTogetherAndKeepsWhatItShows() throws {
        let view = VectorView(extent: SIMD2(64, 64), place: SIMD2(100, 10), nodes: 1..<3)
        let outer = try #require(try view.showing(change(SIMD4(10, 12, 18, 20), margin: 3)))
        let inner = try #require(try outer.showing(change(SIMD4(11, 13, 11, 13))))
        expectNoDifference([outer.origin, outer.extent, outer.place, SIMD2(outer.viewport)], [SIMD2(6, 8), SIMD2(16, 16), SIMD2(106, 18), SIMD2(64, 64)])
        expectNoDifference([inner.origin, inner.extent, inner.place, SIMD2(inner.viewport)], [SIMD2(10, 12), SIMD2(2, 2), SIMD2(110, 22), SIMD2(64, 64)])
        #expect(inner.nodes == view.nodes)
    }

    @Test(arguments: [SIMD4(39, 39, 38, 38), SIMD4(39, 10, 38, 20), SIMD4(10, 39, 20, 38), SIMD4(70, 10, 80, 20)] as [SIMD4<Float>]) func aChangeThatIsEmptyOrBesideTheViewShowsNothing(
        bounds: SIMD4<Float>
    ) throws { #expect(try VectorView(extent: SIMD2(64, 64)).showing(change(bounds)) == nil) }

    @Test func aCropPastTheLastPlaceOfATargetIsRefused() {
        let view = VectorView(extent: SIMD2(4, 4), place: SIMD2(.max, 0))
        #expect(throws: RenderingError.unmet(.parameters)) { try view.showing(change(SIMD4(1, 0, 4, 4))) }
    }
}
