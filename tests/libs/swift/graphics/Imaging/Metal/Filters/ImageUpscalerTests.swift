internal import CoreGraphics
internal import CoreImage
internal import CustomDump
internal import Fixtures
internal import Imaging
internal import Rendering
internal import TestSupport
internal import Testing

// --- [TESTS] ---------------------------------------------------------------------------

struct ImageUpscalerTests {
    @Test func refusesAFactorTheSystemDoesNotOffer() { #expect(throws: RenderingError.unmet(.parameters)) { _ = try ImageUpscaler(factor: 1) } }

    @Test(.gpu, .enabled(if: !ImageUpscaler.factors.isEmpty)) func joinsTilesOfAWidePictureWithoutASeam() async throws {
        let factor = try #require(ImageUpscaler.factors.min())
        let upscaler = try ImageUpscaler(factor: factor)
        switch try upscaler.model {
        case .ready: ()
        case .missing, .downloading: try Test.cancel("The model of the upscaler is not on this machine")
        }
        let wide = CGRect(x: 0, y: 0, width: 2_400, height: 256)
        let picture = CIImage(color: .white).cropped(to: CGRect(x: 1_200, y: 0, width: 1_200, height: 256)).composited(over: CIImage(color: .black).cropped(to: wide))
        let enlarged = try await upscaler.upscale(picture)
        expectNoDifference(enlarged.extent.size, CGSize(width: wide.width * CGFloat(factor), height: wide.height * CGFloat(factor)))
        let seam = try await RasterRevision(enlarged).preview(maximumPixelDimension: 2_400)
        let pixels = try Raster(seam)
        #expect((0..<1_100).allSatisfy { column in pixels[column, 128].x < 16 })
        #expect((1_300..<2_400).allSatisfy { column in pixels[column, 128].x > 239 })
    }
}
