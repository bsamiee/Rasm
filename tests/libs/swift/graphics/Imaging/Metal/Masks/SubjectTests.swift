internal import CoreGraphics
internal import CustomDump
internal import Fixtures
internal import Imaging
internal import Rendering
internal import TestSupport
internal import Testing

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.gpu) struct SubjectTests {
    @Test func aSubjectIsCutOutByAMatteOfAnotherSize() async throws {
        let picture = Raster<SIMD4<UInt8>>(width: 32, height: 16) { x, _ in x < 16 ? SIMD4(200, 40, 40, 255) : SIMD4(40, 40, 200, 255) }
        let matte = Raster<SIMD4<UInt8>>(width: 8, height: 4) { x, _ in x < 4 ? SIMD4(255, 255, 255, 255) : SIMD4(0, 0, 0, 255) }
        let cutout = try await Renderer.shared(for: GPU.current.device).cutout(of: RasterRevision(picture.image()), by: RasterRevision(matte.image()))
        let pixels = try await Raster(cutout.preview(longestSide: 32))
        expectNoDifference([pixels.width, pixels.height], [32, 16])
        expectNoDifference([(4, 4), (28, 4), (4, 12), (28, 12)].map { x, y in pixels[x, y].w > 127 }, [true, false, true, false])
    }
}
