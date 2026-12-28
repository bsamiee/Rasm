internal import CustomDump
internal import Testing
internal import VectorLayout

@testable internal import Rendering

// --- [FIXTURES] ------------------------------------------------------------------------

private func triangle(at origin: SIMD2<Float>, size: Float) -> [SIMD2<Float>] { [origin, origin + SIMD2(size, 0), origin + SIMD2(size / 2, size)] }

private func path(through corners: [SIMD2<Float>]) -> VectorPath {
    VectorPath(subpaths: .connecting(corners.indices.map { index in .line(corners[index], corners[(index + 1) % corners.count]) }), fillColor: .one)
}

private func corners(at position: Int, in scene: VectorScene) -> [SIMD2<Float>] {
    let shape = scene.path(at: position)
    return scene.curves[Int(shape.first_curve)..<Int(shape.first_curve + shape.curve_count)].map { curve in curve.start + shape.transform.rows.2 }
}

// --- [TESTS] ---------------------------------------------------------------------------

struct VectorSceneTests {
    @Test(arguments: [1, Int.max]) func everyPathIsReadBackWhereItLies(parallelPathThreshold: Int) {
        let shapes = (0..<24).map { (index: Int) -> [SIMD2<Float>] in
            let (row, column) = index.quotientAndRemainder(dividingBy: 6)
            return triangle(at: SIMD2(Float(10 * column), Float(10 * row)), size: index.isMultiple(of: 2) ? 12 : 18)
        }
        let scene = VectorScene(paths: shapes.map(path), width: 256, height: 256, configuration: .init(parallelPathThreshold: parallelPathThreshold))
        expectNoDifference(scene.pathIndices.indices.map { corners(at: $0, in: scene) }, shapes)
        #expect(scene.curves.count == 6, "Copies of one triangle store its three curves again")
    }

    @Test(
        arguments: [
            .line(SIMD2(4, 4), SIMD2(4, 4)), .line(SIMD2(.infinity, 0), SIMD2(10, 10)), .quadratic(SIMD2(5, 5), SIMD2(5, 5), SIMD2(5, 5)), .quadratic(SIMD2(.nan, 0), SIMD2(10, 10), SIMD2(20, 0)),
            .cubic(SIMD2(0, 0), SIMD2(0, 80), SIMD2(80, .nan), SIMD2(80, 0))
        ] as [VectorSegment]) func aPathThatCoversNothingLeavesTheOthersInPlace(segment: VectorSegment)
    {
        let paths = [VectorPath(subpaths: .connecting([segment]), fillColor: .one), path(through: triangle(at: .zero, size: 12))]
        expectNoDifference(VectorScene(paths: paths, width: 128, height: 128).pathIndices, [1])
    }
}
