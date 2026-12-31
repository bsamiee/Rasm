internal import CoreGraphics
internal import CustomDump
internal import Rendering
internal import Testing

@testable internal import Effects

// --- [TESTS] ---------------------------------------------------------------------------

struct EffectFrameTests {
    private static let tall = EffectFrame(bounds: CGRect(x: 0, y: 0, width: 3, height: 101), context: .idle, raster: SIMD2(2, 51))

    @Test func eachAxisKeepsItsOwnPitchAtAReducedResolution() {
        let wide = EffectFrame(bounds: CGRect(x: 0, y: 0, width: 101, height: 3), context: .idle, raster: SIMD2(51, 2))
        expectNoDifference(Self.tall.pixelSize, CGSize(width: 1.5, height: 101.0 / 51))
        expectNoDifference(wide.pixelSize, CGSize(width: 101.0 / 51, height: 1.5))
    }

    @Test func partsOfAFrameMeetAtOneEdgeAndCoverEveryRow() throws {
        let parts = try PictureWindows(over: SIMD2(2, 51), reading: .zero, side: 29).windows().map(Self.tall.part)
        let starts = parts.map { part in -part.bounds.minY }
        let end = zip(starts, parts).suffix(1).first.map { start, part in start + (part.canvas?.height ?? 0) }
        expectNoDifference(parts.map(\.raster), [SIMD2(2, 29), SIMD2(2, 22)])
        expectNoDifference(starts, [0, 29 * (101.0 / 51)])
        #expect(abs((end ?? 0) - 101) < 1e-9)
    }
}
