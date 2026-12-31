internal import CoreGraphics
internal import CustomDump
internal import Fixtures
internal import Testing

@testable internal import Automation

// --- [TESTS] ---------------------------------------------------------------------------

struct CapturePlanTests {
    @Test(arguments: [([7, 9, 7], [7, 9], [0, 1, 0]), ([9, 7, 9, 7], [9, 7], [0, 1, 0, 1]), ([], [], [])] as [([CGWindowID], [CGWindowID], [Int])])
    func repeatedWindowsShareDiscoveryAndKeepEveryPosition(requested: [CGWindowID], unique: [CGWindowID], offsets: [Int]) throws {
        let order = try #require(Capture.Source.windows(numbers: requested).windowOrder)
        expectNoDifference(order.numbers, unique)
        expectNoDifference(order.offsets, offsets)
    }

    @Test(arguments: [Capture.Source.element(ref: .control(3)), .region(frame: .zero, window: 7)]) func aCropNeedsNoWindowList(source: Capture.Source) { #expect(source.windowOrder == nil) }
}

struct CaptureImageTests {
    private let area = CGRect(x: 100, y: 200, width: 80, height: 60)
    private let button = Capture.Annotation(frame: CGRect(x: 120, y: 220, width: 30, height: 20), label: "2", window: 7)
    private let image: CGImage

    init() throws { image = try CGImage.drawn(width: 160, height: 120, fill: .white) }

    @Test func aLabelIsDrawnOnlyInThePictureOfItsWindow() throws {
        let other = Capture.Annotation(frame: button.frame, label: "3", window: 8)
        let unscoped = Capture.Annotation(frame: button.frame, label: button.label)
        let first = try Raster(image.annotated(with: [button, other], in: area, windows: [7]))
        #expect(try first == Raster(image.annotated(with: [button], in: area, windows: [7])))
        #expect(try first != Raster(image.annotated(with: [button, other], in: area, windows: [8])))
        #expect(try first == Raster(image.annotated(with: [unscoped], in: area, windows: [9])))
    }

    @Test func theScaledPictureStrokesBothContributorsAndDrawsTheirTextInTheRequestedColors() throws {
        let menu = Capture.Annotation(frame: CGRect(x: 165, y: 220, width: 10, height: 20), label: "8", window: 12)
        let style = Capture.AnnotationStyle(fillColor: CGColor(srgbRed: 0, green: 0, blue: 1, alpha: 1), textColor: CGColor(srgbRed: 0, green: 1, blue: 0, alpha: 1), fontSize: 17)
        let marked = try Raster(image.annotated(with: [button, menu], in: area, windows: [7, 12], style: style))
        #expect(marked[40, 60] == SIMD4(0, 0, 255, 255))
        #expect(marked[130, 60] == SIMD4(0, 0, 255, 255))
        #expect(marked[5, 114] == SIMD4(repeating: 255))
        #expect(marked.values.contains { pixel in pixel.y > max(pixel.x, pixel.z) })
    }

    @Test func aPictureNoLabelMeetsIsReturnedAsItIs() throws {
        #expect(try image.annotated(with: [button], in: area, windows: [9]) === image)
        #expect(try image.annotated(with: [button], in: area.offsetBy(dx: 500, dy: 0), windows: [7]) === image)
    }
}
