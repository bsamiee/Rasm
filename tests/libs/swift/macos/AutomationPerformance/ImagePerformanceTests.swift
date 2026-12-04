import CoreGraphics
import XCTest

@testable import Automation

// --- [CONSTANTS] -----------------------------------------------------------------------

private let bands: Int = 16
private let lines: Int = 48
private let regions: Int = 32

// --- [OPERATIONS] ----------------------------------------------------------------------

final class ImagePerformanceTests: XCTestCase {
    private static func paint() throws -> CGContext {
        let display: CGDirectDisplayID = CGMainDisplayID()
        let mode: CGDisplayMode = try XCTUnwrap(CGDisplayCopyDisplayMode(display))
        let context: CGContext = try XCTUnwrap(
            unsafe CGContext(
                data: nil,
                width: mode.pixelWidth,
                height: mode.pixelHeight,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: CGDisplayCopyColorSpace(display),
                bitmapInfo: CGBitmapInfo(alpha: .premultipliedFirst, byteOrder: .order32Little),
            )
        )
        for band in 0..<bands {
            let level = CGFloat(band) / CGFloat(bands - 1)
            context.setFillColor(red: level, green: level, blue: level, alpha: 1)
            context.fill(CGRect(x: 0, y: band * context.height / bands, width: context.width, height: (band + 1) * context.height / bands - band * context.height / bands))
        }
        return context
    }

    func testDrewScansADisplaySizedFrameChangedInItsLastRows() throws {
        let still: CGContext = try Self.paint()
        let drawn: CGContext = try Self.paint()
        drawn.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
        drawn.fill(CGRect(x: 0, y: 0, width: drawn.width, height: drawn.height / lines))
        benchmark([.manuallyStart, .manuallyStop]) {
            guard let first = still.makeImage(), let second = still.makeImage(), let after = drawn.makeImage() else {
                XCTFail("makeImage refused a \(still.width)x\(still.height) frame")
                return
            }
            startMeasuring()
            let changed = Result { () throws(ApplicationFailure) -> Bool in try after.drew(after: first, second) }
            stopMeasuring()
            XCTAssertEqual(changed, .success(true))
        }
    }

    func testContrastsReadTextRowRegionsOfADisplaySizedFrame() throws {
        let still: CGContext = try Self.paint()
        let areas: [CGRect] = (0..<regions).map { (index: Int) -> CGRect in
            CGRect(x: still.width / 8, y: index * still.height / regions, width: still.width / 2, height: still.height / lines)
        }
        benchmark([.manuallyStart, .manuallyStop]) {
            guard let image = still.makeImage() else {
                XCTFail("makeImage refused a \(still.width)x\(still.height) frame")
                return
            }
            startMeasuring()
            let contrasts = Result { () throws(ApplicationFailure) -> [Float] in try image.contrasts(in: areas) }
            stopMeasuring()
            XCTAssertEqual(contrasts.map(\.count), .success(areas.count))
        }
    }
}
