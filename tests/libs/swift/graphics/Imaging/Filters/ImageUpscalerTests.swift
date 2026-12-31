internal import CoreVideo
internal import CustomDump
internal import Foundation
internal import Rendering
internal import Testing

@testable internal import Imaging

// --- [TESTS] ---------------------------------------------------------------------------

struct ImageUpscalerTests {
    @Test func aFactorTheSystemDoesNotOfferIsRefused() { #expect(throws: RenderingError.unmet(.parameters)) { _ = try ImageUpscaler(factor: 1) } }

    @Test(
        arguments: [
            ([kCVPixelFormatType_32BGRA, kCVPixelFormatType_64RGBAHalf, kCVPixelFormatType_32RGBA], kCVPixelFormatType_64RGBAHalf),
            ([kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange], kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange),
            ([kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, kCVPixelFormatType_OneComponent12], kCVPixelFormatType_OneComponent12),
            ([kCVPixelFormatType_OneComponent12, kCVPixelFormatType_OneComponent16], kCVPixelFormatType_OneComponent16), ([OSType.max], nil), ([], nil)
        ] as [([OSType], OSType?)]) func aPictureIsEnlargedInTheDeepestFormatTheSystemTakes(offered: [OSType], taken: OSType?)
    { expectNoDifference(ImageUpscaler.deepest(of: offered), taken) }
}
