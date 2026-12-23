internal import CustomDump
internal import Foundation
internal import Testing
internal import VectorLayout

@testable internal import Rendering

// --- [TESTS] ---------------------------------------------------------------------------

struct MetalPipelineUnitTests {
    @Test func packsAndClampsPoint16QuantizedCoordinatesAndCurveFlag() {
        let exact = Point16(x: 12_345, y: 23_456, isCurve: true)
        expectNoDifference(exact.packed, 0x5BA0_B039)
        expectNoDifference(exact.x, 12_345)
        expectNoDifference(exact.y, 23_456)
        expectNoDifference(exact.isCurve, true)

        let clamped = Point16(x: 50_000, y: 40_000, isCurve: false)
        expectNoDifference(clamped.packed, 0x7FFF_7FFF)
        expectNoDifference(clamped.x, 0x7FFF)
        expectNoDifference(clamped.y, 0x7FFF)
        expectNoDifference(clamped.isCurve, false)
    }

    @Test func splitsNonMonotonicQuadraticAtExactExtremumAndHandlesDegenerateAndSharpCurves() {
        let arch = VectorGeometry.splitQuadraticMonotonic(SIMD2<Float>(0, 0), SIMD2<Float>(10, 20), SIMD2<Float>(20, 0))
        expectNoDifference(arch.count, 2)
        let tolerance: Float = 1e-4
        let delta0X: Float = abs(arch[0].p2.x - 10)
        let delta0Y: Float = abs(arch[0].p2.y - 10)
        let delta1X: Float = abs(arch[1].p0.x - 10)
        let delta1Y: Float = abs(arch[1].p0.y - 10)
        #expect(delta0X < tolerance)
        #expect(delta0Y < tolerance)
        #expect(delta1X < tolerance)
        #expect(delta1Y < tolerance)

        let sharp = VectorGeometry.subdivideOutliner(SIMD2<Float>(0, 0), SIMD2<Float>(10, 0), SIMD2<Float>(10, 10))
        expectNoDifference(sharp.count, 2)

        let hairpin = VectorGeometry.subdivideOutliner(SIMD2<Float>(0, 0), SIMD2<Float>(20, 0), SIMD2<Float>(0, 1))
        let hairpinCount = hairpin.count
        #expect(hairpinCount >= 4)

        let smooth = VectorGeometry.subdivideOutliner(SIMD2<Float>(0, 0), SIMD2<Float>(10, 0), SIMD2<Float>(20, 1))
        expectNoDifference(smooth.count, 1)

        let degenerateQuad = VectorGeometry.subdivideOutliner(SIMD2<Float>(5, 5), SIMD2<Float>(5, 5), SIMD2<Float>(5, 5))
        expectNoDifference(degenerateQuad.count, 0)

        let nonFinite = VectorGeometry.splitQuadraticMonotonic(SIMD2<Float>(.nan, 0), SIMD2<Float>(10, 10), SIMD2<Float>(20, 0))
        expectNoDifference(nonFinite.count, 0)

        let degenerateScene = VectorGeometry.buildScene(
            paths: [
                VectorPath(segments: [.line(SIMD2<Float>(4, 4), SIMD2<Float>(4, 4)), .line(SIMD2<Float>(.infinity, 0), SIMD2<Float>(10, 10))], fillColor: SIMD4<Float>(1, 0, 0, 1)),
                VectorPath(segments: [.cubic(SIMD2<Float>(0, 0), SIMD2<Float>(0, 80), SIMD2<Float>(80, -80), SIMD2<Float>(80, 0))], fillColor: SIMD4<Float>(0, 1, 0, 1))
            ], viewportWidth: 128, viewportHeight: 128)
        expectNoDifference(degenerateScene.primitives.count, 1)
        #expect(degenerateScene.primitives[0].quadCount >= 2)
    }

    @Test func sharesTranslatedVectorPointsAndSeparatesDistinctShapesAndScales() {
        let triangle = VectorPath(
            segments: [.line(SIMD2<Float>(8, 8), SIMD2<Float>(56, 8)), .line(SIMD2<Float>(56, 8), SIMD2<Float>(32, 56)), .line(SIMD2<Float>(32, 56), SIMD2<Float>(8, 8))],
            fillColor: SIMD4<Float>(1, 0, 0, 1))
        let shiftedTint = VectorPath(
            segments: [.line(SIMD2<Float>(18, 18), SIMD2<Float>(66, 18)), .line(SIMD2<Float>(66, 18), SIMD2<Float>(42, 66)), .line(SIMD2<Float>(42, 66), SIMD2<Float>(18, 18))],
            fillColor: SIMD4<Float>(0, 1, 0, 1))
        let scene = VectorGeometry.buildScene(paths: [triangle, shiftedTint], viewportWidth: 64, viewportHeight: 64)
        expectNoDifference(scene.primitives.count, 2)
        expectNoDifference(scene.deduplicatedGeometryCount, 1)
        expectNoDifference(scene.primitives[0].pointOffset, scene.primitives[1].pointOffset)
        expectNoDifference(scene.primitives[0].quadCount, 3)

        let alternate = VectorPath(
            segments: [
                .line(SIMD2<Float>(8, 8), SIMD2<Float>(56, 8)), .line(SIMD2<Float>(56, 8), SIMD2<Float>(56, 56)), .line(SIMD2<Float>(56, 56), SIMD2<Float>(8, 56)),
                .line(SIMD2<Float>(8, 56), SIMD2<Float>(8, 8))
            ], fillColor: triangle.fillColor)
        let variants = VectorGeometry.buildScene(paths: [triangle, alternate], viewportWidth: 64, viewportHeight: 64)
        expectNoDifference(variants.deduplicatedGeometryCount, 2)
        #expect(variants.primitives[0].pointOffset != variants.primitives[1].pointOffset)

        let parallelPaths: [VectorPath] = (0..<24).map { index in
            let dx = Float((index % 6) * 10)
            let dy = Float((index / 6) * 10)
            let shift = SIMD2<Float>(dx, dy)
            let scale: Float = index.isMultiple(of: 2) ? 1 : 1.5
            return VectorPath(
                segments: [
                    .line(shift + SIMD2<Float>(0, 0), shift + SIMD2<Float>(12 * scale, 0)), .line(shift + SIMD2<Float>(12 * scale, 0), shift + SIMD2<Float>(6 * scale, 12 * scale)),
                    .line(shift + SIMD2<Float>(6 * scale, 12 * scale), shift + SIMD2<Float>(0, 0))
                ], fillColor: SIMD4<Float>(1, Float(index) / 24, 0, 1))
        }
        let parallelScene = VectorGeometry.buildScene(paths: parallelPaths, viewportWidth: 256, viewportHeight: 256)
        expectNoDifference(parallelScene.primitives.count, 24)
        expectNoDifference(parallelScene.deduplicatedGeometryCount, 2)
        expectNoDifference(parallelScene.primitives[0].pointOffset, parallelScene.primitives[2].pointOffset)
        expectNoDifference(parallelScene.primitives[1].pointOffset, parallelScene.primitives[3].pointOffset)
    }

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
