internal import Testing
internal import simd

@testable internal import Rendering

// --- [FIXTURES] ------------------------------------------------------------------------

private func area(_ start: SIMD2<Float>, _ control: SIMD2<Float>, _ end: SIMD2<Float>) -> Float { (2 * simd_cross(start, control).z + 2 * simd_cross(control, end).z + simd_cross(start, end).z) / 6 }

private func point(on curve: [SIMD2<Float>], at ratio: Float) -> SIMD2<Float> {
    curve.count > 1 ? point(on: zip(curve, curve.dropFirst()).map { first, second in first + (second - first) * ratio }, at: ratio) : curve[0]
}

// --- [TESTS] ---------------------------------------------------------------------------

struct VectorPathTests {
    @Test(
        arguments: [(SIMD2(0, 0), SIMD2(10, 20), SIMD2(20, 0)), (SIMD2(5, 2), SIMD2(35, 22), SIMD2(15, -8)), (SIMD2(5, 2), SIMD2(25, 22), SIMD2(5, 2)), (SIMD2(5, 2), SIMD2(15, 2), SIMD2(25, 12))]
            as [(SIMD2<Float>, SIMD2<Float>, SIMD2<Float>)]) func aCurveIsCutWhereItTurnsBackAndKeepsItsArea(start: SIMD2<Float>, control: SIMD2<Float>, end: SIMD2<Float>)
    {
        let pieces = VectorSegment.monotonicQuadratics(from: start, control: control, to: end)
        let turning = pieces.filter { piece in simd_distance(piece.p1, simd_clamp(piece.p1, simd_min(piece.p0, piece.p2), simd_max(piece.p0, piece.p2))) > 1e-4 }
        let areas = pieces.map { piece in area(piece.p0, piece.p1, piece.p2) }
        #expect(turning.isEmpty)
        #expect(abs(areas.reduce(0, +) - area(start, control, end)) < 1e-2)
    }

    @Test(arguments: [1, 0.25, 0.01] as [Float]) func aCubicIsDrawnWithinItsTolerance(tolerance: Float) {
        let cubic: [SIMD2<Float>] = [SIMD2(0, 0), SIMD2(0, 80), SIMD2(80, -80), SIMD2(80, 0)]
        let pieces = VectorSegment.cubic(cubic[0], cubic[1], cubic[2], cubic[3]).quadratics(within: tolerance)
        let distances = (0...256).map { step -> Float in
            let position = Float(step) / 256 * Float(pieces.count)
            let index = min(Int(position), pieces.count - 1)
            let piece = pieces[index]
            return simd_distance(point(on: [piece.p0, piece.p1, piece.p2], at: position - Float(index)), point(on: cubic, at: Float(step) / 256))
        }
        #expect(distances.filter { distance in distance > tolerance + 1e-4 } == [])
    }
}
