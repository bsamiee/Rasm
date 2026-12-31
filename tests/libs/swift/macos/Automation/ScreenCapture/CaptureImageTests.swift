internal import CoreGraphics
internal import Fixtures
internal import Testing

@testable internal import Automation

// --- [TESTS] ---------------------------------------------------------------------------

struct CaptureImageTests {
    private static let area = CGRect(x: 0, y: 0, width: 80, height: 60)

    private func pixels(_ image: CGImage) throws -> Raster<SIMD4<UInt8>> { try Raster(image) }

    @Test func aLabelIsDrawnOnlyInThePictureOfItsWindow() throws {
        let image = try CGImage.drawn(width: 80, height: 60, fill: .white)
        let frame = CGRect(x: 20, y: 20, width: 30, height: 20)
        let labels = [Capture.Annotation(frame: frame, label: "2", window: 7), Capture.Annotation(frame: frame, label: "3", window: 8)]
        let first = try pixels(image.annotated(with: labels, in: Self.area, windows: [7]))
        let second = try pixels(image.annotated(with: labels, in: Self.area, windows: [8]))
        let unscoped = try pixels(image.annotated(with: [Capture.Annotation(frame: frame, label: "2")], in: Self.area, windows: [9]))
        #expect(try first == pixels(image.annotated(with: [labels[0]], in: Self.area, windows: [7])))
        #expect(first != second)
        #expect(first == unscoped)
    }

    @Test func aPictureNoLabelMeetsIsReturnedAsItIs() throws {
        let image = try CGImage.drawn(width: 80, height: 60, fill: .white)
        let label = Capture.Annotation(frame: CGRect(x: 20, y: 20, width: 30, height: 20), label: "2", window: 7)
        #expect(try image.annotated(with: [label], in: Self.area, windows: [9]) === image)
        #expect(try image.annotated(with: [label], in: Self.area.offsetBy(dx: 500, dy: 0), windows: [7]) === image)
    }
}
