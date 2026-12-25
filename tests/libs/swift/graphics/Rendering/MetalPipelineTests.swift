internal import CoreGraphics
internal import CustomDump
internal import Foundation
internal import Testing
internal import VectorLayout
internal import simd

@testable internal import Rendering

// --- [FIXTURES] ------------------------------------------------------------------------

private func triangle(at origin: SIMD2<Float>, size: Float) -> [SIMD2<Float>] { [origin, origin + SIMD2(size, 0), origin + SIMD2(size / 2, size)] }

private func path(through corners: [SIMD2<Float>]) -> VectorPath { VectorPath(segments: corners.indices.map { index in .line(corners[index], corners[(index + 1) % corners.count]) }, fillColor: .one) }

private func corners(of primitive: VectorPrimitive, in scene: VectorScene) -> [SIMD2<Float>] {
    (0..<Int(primitive.quadCount)).map { line in
        let stored = scene.points[Int(primitive.pointOffset) + 3 * line].packed
        return primitive.bounds.lowHalf + SIMD2(Float(stored & 0x7FFF), Float(stored >> 16 & 0x7FFF)) / 0x7FFF * primitive.bounds.highHalf
    }
}

private func area(_ start: SIMD2<Float>, _ control: SIMD2<Float>, _ end: SIMD2<Float>) -> Float { (2 * simd_cross(start, control).z + 2 * simd_cross(control, end).z + simd_cross(start, end).z) / 6 }

private func point(on curve: [SIMD2<Float>], at ratio: Float) -> SIMD2<Float> {
    curve.count > 1 ? point(on: zip(curve, curve.dropFirst()).map { first, second in first + (second - first) * ratio }, at: ratio) : curve[0]
}

// --- [TESTS] ---------------------------------------------------------------------------

struct MetalPipelineUnitTests {

    // --- [POINTS]

    @Test(arguments: [(12_345, 12_345), (0x7FFF, 0x7FFF), (0x8000, 0x7FFF), (.max, 0x7FFF)] as [(UInt16, UInt32)]) func aCoordinateKeepsToTheFifteenBitsItsShaderReads(
        coordinate: UInt16, stored: UInt32
    ) {
        let points = [false, true].map { isCurve in Point16(x: coordinate, y: coordinate, isCurve: isCurve) }
        expectNoDifference(points.map(\.packed), [stored << 16 | stored, stored << 16 | 0x8000 | stored])
    }

    @Test(arguments: [1, Int.max]) func everyPathIsReadBackWhereItLies(parallelPathThreshold: Int) {
        let shapes = (0..<24).map { (index: Int) -> [SIMD2<Float>] in
            let (row, column) = index.quotientAndRemainder(dividingBy: 6)
            return triangle(at: SIMD2(Float(10 * column), Float(10 * row)), size: index.isMultiple(of: 2) ? 12 : 18)
        }
        let scene = VectorGeometry.buildScene(paths: shapes.map(path), viewportWidth: 256, viewportHeight: 256, configuration: .init(parallelPathThreshold: parallelPathThreshold))
        let distances = zip(shapes, scene.primitives).flatMap { shape, primitive in zip(shape, corners(of: primitive, in: scene)).map { corner, stored in simd_distance(corner, stored) } }
        expectNoDifference(distances.count, 72)
        let step: Float = 18 / 0x7FFF
        expectNoDifference(distances.filter { distance in distance > step }, [])
    }

    @Test(arguments: [1, Int.max]) func copiesOfAShapeStoreItsPointsOnce(parallelPathThreshold: Int) {
        let stored = [1, 24].map { count in
            let copies = (0..<count).map { index in path(through: triangle(at: SIMD2(Float(index), 0) * 10, size: 12)) }
            return VectorGeometry.buildScene(paths: copies, viewportWidth: 256, viewportHeight: 256, configuration: .init(parallelPathThreshold: parallelPathThreshold)).points.count
        }
        expectNoDifference(stored[1], stored[0])
    }

    // --- [CURVES]

    @Test(
        arguments: [(SIMD2(0, 0), SIMD2(10, 20), SIMD2(20, 0)), (SIMD2(5, 2), SIMD2(35, 22), SIMD2(15, -8)), (SIMD2(5, 2), SIMD2(25, 22), SIMD2(5, 2)), (SIMD2(5, 2), SIMD2(15, 2), SIMD2(25, 12))]
            as [(SIMD2<Float>, SIMD2<Float>, SIMD2<Float>)]) func aCurveIsCutWhereItTurnsBackAndKeepsItsArea(start: SIMD2<Float>, control: SIMD2<Float>, end: SIMD2<Float>)
    {
        let pieces = VectorGeometry.splitQuadraticMonotonic(start, control, end)
        let turning = pieces.filter { piece in simd_distance(piece.p1, simd_clamp(piece.p1, simd_min(piece.p0, piece.p2), simd_max(piece.p0, piece.p2))) > 1e-4 }
        let areas = pieces.map { piece in area(piece.p0, piece.p1, piece.p2) }
        #expect(turning.isEmpty)
        #expect(abs(areas.reduce(0, +) - area(start, control, end)) < 1e-2)
    }

    @Test(arguments: [0.5, 0.9] as [Float]) func aCurveIsSplitUntilNoPieceTurnsPastTheLimit(cosine: Float) {
        let pieces = VectorGeometry.subdivideOutliner(SIMD2(0, 0), SIMD2(10, 0), SIMD2(10, 10), configuration: .init(outlinerCosThreshold: cosine))
        let turns = pieces.map { piece in simd_dot(simd_normalize(piece.p1 - piece.p0), simd_normalize(piece.p2 - piece.p1)) }
        #expect(turns.min() ?? -1 > cosine)
    }

    @Test func aCurveThatHardlyTurnsStaysWhole() { expectNoDifference(VectorGeometry.subdivideOutliner(SIMD2(0, 0), SIMD2(10, 0), SIMD2(20, 1)).count, 1) }

    @Test(arguments: [0, 1, 3]) func splittingEndsAtItsDepth(depth: Int) {
        let configuration = VectorGeometry.Configuration(outlinerCosThreshold: 1, maxOutlinerSubdivisionDepth: depth)
        expectNoDifference(VectorGeometry.subdivideOutliner(SIMD2(0, 0), SIMD2(10, 0), SIMD2(10, 10), configuration: configuration).count, 1 << depth)
    }

    @Test(arguments: [1, 0.25, 0.01] as [Float]) func aCubicIsDrawnWithinItsTolerance(tolerance: Float) {
        let cubic: [SIMD2<Float>] = [SIMD2(0, 0), SIMD2(0, 80), SIMD2(80, -80), SIMD2(80, 0)]
        let pieces = VectorGeometry.quadratics(cubic[0], cubic[1], cubic[2], cubic[3], tolerance: tolerance, depth: 12)
        let distances = (0...256).map { step -> Float in
            let position = Float(step) / 256 * Float(pieces.count)
            let index = min(Int(position), pieces.count - 1)
            let piece = pieces[index]
            return simd_distance(point(on: [piece.p0, piece.p1, piece.p2], at: position - Float(index)), point(on: cubic, at: Float(step) / 256))
        }
        #expect(distances.filter { distance in distance > tolerance + 1e-4 } == [])
    }

    @Test(
        arguments: [
            .line(SIMD2(4, 4), SIMD2(4, 4)), .line(SIMD2(.infinity, 0), SIMD2(10, 10)), .quadratic(SIMD2(5, 5), SIMD2(5, 5), SIMD2(5, 5)), .quadratic(SIMD2(.nan, 0), SIMD2(10, 10), SIMD2(20, 0)),
            .cubic(SIMD2(0, 0), SIMD2(0, 80), SIMD2(80, .nan), SIMD2(80, 0))
        ] as [VectorSegment]) func aPathThatCoversNothingLeavesTheOthersInPlace(segment: VectorSegment)
    {
        let paths = [VectorPath(segments: [segment], fillColor: .one), path(through: triangle(at: .zero, size: 12))]
        expectNoDifference(VectorGeometry.buildScene(paths: paths, viewportWidth: 128, viewportHeight: 128).pathIndices, [1])
    }

    // --- [STROKES]

    @Test func aStrokeFarFromTheOriginKeepsThePhaseOfItsDashes() throws {
        let origin = CGFloat(1 << 25)
        let line = CGMutablePath()
        line.move(to: CGPoint(x: origin, y: origin))
        line.addLine(to: CGPoint(x: origin + 24, y: origin))
        let stroke = VectorPath(stroking: line, color: .one, width: 4, dash: [4, 4], phase: 2, transform: .init(translationX: -origin, y: 4 - origin))
        let scene = VectorGeometry.buildScene(paths: [stroke], viewportWidth: 24, viewportHeight: 8)
        let edges = corners(of: try #require(scene.primitives.first), in: scene).map { corner in (corner.x * 64).rounded() / 64 }
        expectNoDifference(Set(edges), [0, 2, 6, 10, 14, 18, 22, 24])
    }

    // --- [TIMESTAMPS]

    @Test func deduplicatesAdjacentAndZeroTimestampsAndComputesDuration() {
        let rawTicks: [UInt64] = [0, 100, 100, 250, 0, 250, 410, 410]
        let payload = rawTicks.map(\.littleEndian).withUnsafeBytes { buffer in unsafe Data(buffer) }
        expectNoDifference(TimestampPrimer.deduplicatedTicks(from: payload), [100, 250, 410])

        let sample = TimestampSample(startTicks: 1_000, endTicks: 25_001_000)
        expectNoDifference(sample.elapsedTicks, 25_000_000)
        expectNoDifference(sample.duration(timestampFrequency: 1_000_000_000), .milliseconds(25))
        expectNoDifference(TimestampSample(startTicks: 20, endTicks: 10).duration(timestampFrequency: 1_000), nil)
    }
}
