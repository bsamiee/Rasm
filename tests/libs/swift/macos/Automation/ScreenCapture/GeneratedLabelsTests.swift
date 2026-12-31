internal import CoreGraphics
internal import CustomDump
internal import Fixtures
internal import Testing

@testable internal import Automation

// --- [TESTS] ---------------------------------------------------------------------------

struct GeneratedLabelsTests {
    @Test(
        arguments: [
            (CGRect(x: 110, y: 60, width: 20, height: 20), 4, CGSize(width: 56, height: 56)), (CGRect(x: 100, y: 50, width: 10, height: 10), 4, CGSize(width: 28, height: 28)),
            (CGRect(x: 110, y: 60, width: 20, height: 20), 0, CGSize(width: 40, height: 40)), (CGRect(x: 100, y: 50, width: 10, height: 10), 6, CGSize(width: 32, height: 32)),
            (CGRect(x: 400, y: 400, width: 20, height: 20), 4, nil)
        ] as [(CGRect, CGFloat, CGSize?)]) func aControlIsCutWithAMarginAndNeverBeyondItsPicture(control: CGRect, margin: CGFloat, expected: CGSize?) throws
    {
        let image = try CGImage.drawn(width: 200, height: 100, fill: .white)
        let cut = GeneratedLabel.crop(control, from: image, showing: CGRect(x: 100, y: 50, width: 100, height: 50), margin: margin)
        expectNoDifference(cut.map { image in CGSize(width: image.width, height: image.height) }, expected)
    }
}
