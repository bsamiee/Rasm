internal import CoreGraphics
internal import CoreImage
internal import CustomDump
internal import Fixtures
internal import Foundation
internal import Imaging
internal import TestSupport
internal import Testing

// --- [TESTS] ---------------------------------------------------------------------------

struct ImageUpscalerTests {
    @Test(.gpu, arguments: [1, 0.5]) func aWidePictureIsEnlargedInTilesWithoutASeam(coverage: Double) async throws {
        let upscaler = try ImageUpscaler(factor: #require(ImageUpscaler.factors.min()))
        let factor =
            switch try upscaler.model {
            case .ready: upscaler.factor
            case .missing, .downloading: try Test.cancel("The model of the upscaler is not on this machine")
            }
        let picture = Raster<SIMD4<UInt8>>(width: 2_400, height: 256) { x, y in
            let level = UInt8(coverage * (128 + 100 * sin(2 * .pi * Double(x + y) / 300)))
            return SIMD4(level, level, level, UInt8(coverage * 255))
        }
        let enlarged = try await upscaler.upscale(CIImage(cgImage: picture.image()).transformed(by: CGAffineTransform(translationX: 40, y: -24)))
        expectNoDifference(enlarged.extent, CGRect(x: 40 * factor, y: -24 * factor, width: picture.width * factor, height: picture.height * factor))
        let reduced = try await RasterRevision(enlarged).preview(longestSide: picture.width)
        try Raster(reduced).expect(matches: picture, within: 16)
    }
}
