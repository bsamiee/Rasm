internal import CoreGraphics
internal import Fixtures
internal import Foundation
internal import ImageIO
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import ShadingLayout
internal import TestSupport
internal import Testing
internal import UniformTypeIdentifiers

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.gpu) struct FieldPictureTests {
    @Test(.temporaryFolder) func aReplacedFileSuppliesItsNewPageBeforeTheNextCrop() throws {
        let url = try TemporaryFolder.current.url.appending(component: "strip.tiff")
        let device = try GPU.current.device
        let red = SIMD4<UInt8>(255, 0, 0, 255)
        let green = SIMD4<UInt8>(0, 255, 0, 255)
        func replace(_ pixels: [SIMD4<UInt8>]) throws {
            let image = try Raster(width: 2, height: 1, values: pixels).image()
            let data = NSMutableData()
            let destination = try #require(CGImageDestinationCreateWithData(data, UTType.tiff.identifier as CFString, 1, nil))
            CGImageDestinationAddImage(destination, image, [kCGImagePropertyOrientation: CGImagePropertyOrientation.right.rawValue] as CFDictionary)
            try #require(CGImageDestinationFinalize(destination))
            try data.write(to: url, options: .atomic)
        }
        try replace([red, green])
        let page = FieldPicture.file(url, holds: .data)
        let original = try page.texture(on: device)
        #expect(try page.texture(on: device) === original)
        let pixels = try Raster<SIMD4<UInt8>>(#require(page.opened()))
        try pixels.expect(matches: Raster(width: 1, height: 2, values: [red, green]), within: 1)
        var crop = page
        crop.region = CGRect(x: 0, y: 0, width: 1, height: 1)
        let before = try crop.texture(on: device)
        try replace([green, red])
        #expect(try page.texture(on: device) !== original)
        let after = try crop.texture(on: device)
        #expect(before !== after)
        #expect(try before.raster(.rgba32).values == [SIMD4(1, 0, 0, 1)])
        #expect(try after.raster(.rgba32).values == [SIMD4(0, 1, 0, 1)])
        #expect(throws: RenderingError.unreadable(url)) { try FieldPicture.file(url, page: 1).opened() }
    }

    @Test func colorIsPremultipliedAndDataKeepsTheStraightSamples() throws {
        let device = try GPU.current.device
        let image = try Raster(width: 1, height: 1, values: [SIMD4<UInt8>(128, 0, 0, 128)]).image()
        let picture = FieldPicture.image(image)
        let color = try picture.texture(on: device).raster(.rgba16)
        let data = try picture.holding(.data).texture(on: device).raster(.rgba32)
        try color.expect(matches: Raster(width: 1, height: 1, values: [SIMD4(0.5, 0, 0, 0.5)]), within: 0.005)
        try data.expect(matches: Raster(width: 1, height: 1, values: [SIMD4(1, 0, 0, 0.5)]), within: 0.005)
        #expect(throws: RenderingError.unmet(.capacity(1, limit: 0))) { try picture.numbers(within: 0) }
    }

    @Test(arguments: [CGRect(x: 0, y: 0, width: -1, height: 1), CGRect(x: 0.5, y: 0, width: 1, height: 1), CGRect(x: 1, y: 0, width: 2, height: 1)]) func aCropNeedsWholePixelsInsideItsImage(
        region: CGRect
    ) throws {
        var picture = try FieldPicture.image(Raster(width: 2, height: 1) { _, _ in SIMD4<UInt8>.zero }.image())
        picture.region = region
        #expect(throws: RenderingError.unmet(.region)) { try picture.opened() }
    }
}
