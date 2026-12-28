internal import CoreGraphics
internal import CoreImage
internal import CustomDump
internal import Fixtures
internal import Foundation
internal import ImageIO
internal import Imaging
internal import Rendering
internal import TestSupport
internal import Testing

// --- [FIXTURES] ------------------------------------------------------------------------

private let picture = Raster<SIMD4<UInt8>>(width: 3, height: 7) { x, y in x == 0 ? SIMD4<UInt8>(100, UInt8(15 * y), 20, 128) : SIMD4<UInt8>(UInt8(120 * x), UInt8(35 * y), 200, 255) }

private func written(_ source: CGImageSource?, in space: CFString = CGColorSpace.sRGB) throws -> Raster<SIMD4<UInt8>> {
    let image = try #require(source.flatMap { source in CGImageSourceCreateImageAtIndex(source, 0, nil) })
    return try Raster(image, in: space)
}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.temporaryFolder) struct ImageExportTests {
    private let context = CIContext(options: [.useSoftwareRenderer: true])

    @Test(arguments: [(1, .rgba8, "png", true), (2, .rgba8, "png", false), (3, .rgba16Float, "tiff", true), (100, .rgba8, "png", true)] as [(Int, BitmapLayout, String, Bool)])
    func aFileHoldsThePictureHoweverManyRowsAreWrittenAtOnce(rows: Int, layout: BitmapLayout, type: String, premultiplies: Bool) async throws {
        let url = try TemporaryFolder.current.url.appending(path: "picture.\(type)")
        let context = CIContext(options: [.useSoftwareRenderer: true, .outputPremultiplied: premultiplies])
        try await RasterRevision(picture.image()).export(to: url, layout: layout, context: context, maximumStripBytes: rows * picture.width * layout.bytesPerPixel)
        try written(CGImageSourceCreateWithURL(url as CFURL, nil)).expect(matches: picture, within: 2)
    }

    @Test func aRegionIsMeasuredFromTheBottomLeftAndCutAtTheEdges() async throws {
        let url = try TemporaryFolder.current.url.appending(path: "region.png")
        try await RasterRevision(picture.image()).export(to: url, region: CGRect(x: 1, y: -2, width: 9, height: 5), context: context)
        try written(CGImageSourceCreateWithURL(url as CFURL, nil)).expect(matches: Raster(width: 2, height: 3) { x, y in picture[x + 1, y + 4] }, within: 2)
    }

    @Test func aColorOutsideSRGBStaysWhereNobodyAsksForAConversion() async throws {
        let red = Raster(width: 1, height: 1, values: [SIMD4<UInt8>(255, 0, 0, 255)])
        let image = try red.image(in: CGColorSpace.displayP3)
        let url = try TemporaryFolder.current.url.appending(path: "red.png")
        try await RasterRevision(image).export(to: url, context: context)
        try written(CGImageSourceCreateWithURL(url as CFURL, nil), in: CGColorSpace.displayP3).expect(matches: red, within: 1, "Exported")
        try written(CGImageSourceCreateWithData(image.encoded() as CFData, nil), in: CGColorSpace.displayP3).expect(matches: red, "Encoded")
    }

    @Test func theHighlightsOfAnHDRPictureStayApartInAFileForEveryDisplay() async throws {
        let levels: [Float] = [0.25, 2, 4]
        let texels = levels.map { level in SIMD4(level, level, level, 1) }
        let bytes = texels.withUnsafeBytes { bytes in unsafe Data(bytes) }
        let space = try #require(CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3))
        let bright = CIImage(bitmapData: bytes, bytesPerRow: bytes.count, size: CGSize(width: levels.count, height: 1), format: .RGBAf, colorSpace: space).settingContentHeadroom(4)
        let url = try TemporaryFolder.current.url.appending(path: "bright.png")
        try await RasterRevision(bright).export(to: url, as: ImageEncoding(range: .sdr), context: context)
        let shown = try written(CGImageSourceCreateWithURL(url as CFURL, nil)).values.map(\.x)
        expectNoDifference(shown, Set(shown).sorted())
    }

    @Test(arguments: [8, 16]) func aGrayPictureStaysGrayAndTakesNoCoverageItLacked(depth: Int) async throws {
        let gray = try CGImage.drawn(
            width: 4, height: 3, space: CGColorSpace.genericGrayGamma2_2, layout: depth == 8 ? .init(alpha: .none) : .init(alpha: .none, byteOrder: .order16Little), bitsPerComponent: depth,
            fill: CGColor(gray: 0.5, alpha: 1))
        let url = try TemporaryFolder.current.url.appending(path: "gray.png")
        try await RasterRevision(gray).export(to: url, context: context)
        let kept = try #require(CGImageSourceCreateWithURL(url as CFURL, nil).flatMap { source in CGImageSourceCreateImageAtIndex(source, 0, nil) })
        expectNoDifference(kept.colorSpace?.model, .monochrome)
        expectNoDifference([kept.bitsPerComponent, kept.bitsPerPixel], [depth, depth])
    }

    @Test(
        arguments: [
            ("picture.txt", 84, .refused(.init(.unsupported, stating: "picture.txt: public.plain-text is no format pictures are written in"))), ("picture.png", 83, .unmet(.capacity(21, limit: 20))),
            ("picture.png", 84, .unmet(.gainRange))
        ] as [(String, Int, RenderingError)]) func anExportThatFailsLeavesTheFileThatStoodThere(name: String, budget: Int, failure: RenderingError) async throws
    {
        let folder = try TemporaryFolder.current.url
        let url = folder.appending(path: name)
        try Data("kept".utf8).write(to: url)
        await #expect(throws: failure) {
            let gainMap = try #require(AuxiliaryImage([kCGImageAuxiliaryDataInfoData: Data()] as CFDictionary))
            let encoding = ImageEncoding(range: .sdr, auxiliaryImages: [.hdrGainMap: gainMap])
            try await RasterRevision(picture.image()).export(to: url, as: encoding, layout: .rgba8, context: context, within: PixelBudget(bytes: budget))
        }
        expectNoDifference(try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).map(\.lastPathComponent), [name])
        expectNoDifference(try Data(contentsOf: url), Data("kept".utf8))
    }
}
