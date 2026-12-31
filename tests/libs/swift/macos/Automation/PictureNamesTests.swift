internal import CoreGraphics
internal import CustomDump
internal import Testing

@testable internal import Automation

// --- [TESTS] ---------------------------------------------------------------------------

struct PictureNamesTests {
    @Test(
        arguments: [
            (CGRect(x: 110, y: 60, width: 20, height: 20), CGSize(width: 56, height: 56)), (CGRect(x: 100, y: 50, width: 10, height: 10), CGSize(width: 28, height: 28)),
            (CGRect(x: 400, y: 400, width: 20, height: 20), nil)
        ] as [(CGRect, CGSize?)]) func aControlIsCutWithAMarginAndNeverBeyondItsPicture(control: CGRect, expected: CGSize?) throws
    {
        let canvas = unsafe CGContext(
            data: nil, width: 200, height: 100, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        let context = try #require(canvas)
        let cut = GeneratedLabel.crop(control, from: try #require(context.makeImage()), showing: CGRect(x: 100, y: 50, width: 100, height: 50))
        expectNoDifference(cut.map { image in CGSize(width: image.width, height: image.height) }, expected)
    }
}
