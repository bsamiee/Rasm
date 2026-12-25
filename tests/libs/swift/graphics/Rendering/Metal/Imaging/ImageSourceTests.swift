internal import CoreGraphics
internal import CoreImage
internal import CustomDump
internal import Fixtures
internal import Foundation
internal import ImageIO
internal import Rendering
internal import TestSupport
internal import Testing
internal import UniformTypeIdentifiers

// --- [FIXTURES] ------------------------------------------------------------------------

private func halves(width: Int, height: Int) throws -> CGImage {
    try CGImage.drawn(width: width, height: height) { context in
        context.setFillColor(gray: 0, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width / 2, height: height))
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: width / 2, y: 0, width: width - width / 2, height: height))
    }
}

private func metadata(latitude: String) -> CGImageMetadata {
    let metadata = CGImageMetadataCreateMutable()
    CGImageMetadataSetValueWithPath(metadata, nil, "exif:GPSLatitude" as CFString, latitude as CFString)
    CGImageMetadataSetValueWithPath(metadata, nil, "dc:title" as CFString, "Bridge" as CFString)
    return metadata
}

// --- [TESTS] ---------------------------------------------------------------------------

struct ImageSourceTests {
    @Test func drawsAPageAtTheSizeAskedForInPlaceOfItsPoints() async throws {
        let file = NSMutableData()
        var paper = CGRect(x: 0, y: 0, width: 100, height: 50)
        let consumer = try #require(CGDataConsumer(data: file))
        let document = try #require(unsafe CGContext(consumer: consumer, mediaBox: &paper, nil))
        document.beginPDFPage(nil)
        document.fill(CGRect(x: 0, y: 0, width: 50, height: 50))
        document.endPDFPage()
        document.closePDF()
        let page = try await ImageSource.data(file as Data).decode(maximumPixelDimension: 1_000)
        let pixels = try Raster(page)
        expectNoDifference([pixels.width, pixels.height], [1_000, 500])
        expectNoDifference([pixels[499, 250].x, pixels[500, 250].x], [0, 255])
        let right = try await ImageSource.data(file as Data).decode(maximumPixelDimension: 100, in: CGRect(x: 50, y: 0, width: 50, height: 50))
        expectNoDifference(Set(try Raster(right).values.map(\.x)), [255])
    }

    @Test(arguments: [UTType.png, .jpeg, .tiff]) func cropsAReducedPictureWhereTheFullOneIsCropped(type: UTType) async throws {
        let source = try ImageSource.data(halves(width: 1_024, height: 512).encoded(as: .init(type: type, quality: 1)))
        let space = try #require(CGColorSpace(name: CGColorSpace.displayP3))
        let right = try await source.decode(maximumPixelDimension: 32, in: CGRect(x: 512, y: 0, width: 512, height: 512), colorSpace: space)
        expectNoDifference([right.width, right.height], [32, 32])
        let pixels = try Raster(right, in: CGColorSpace.displayP3)
        expectNoDifference((0..<pixels.width).filter { x in (0..<pixels.height).contains { y in pixels[x, y].x <= 250 } }, [])
    }

    @Test(.temporaryFolder) func rewritesTagsAndLeavesThePixelsAsTheyWereStored() async throws {
        let original = try ImageSource.data(halves(width: 64, height: 32).encoded(as: .init(type: .jpeg, metadata: .replace(metadata(latitude: "52,30N")))))
        let folder = try TemporaryFolder.current.url
        let (turned, bare) = (folder.appending(path: "turned.jpg"), folder.appending(path: "bare.jpg"))
        try original.rewrite(to: turned, .capture(orientation: .right))
        expectNoDifference(try ImageSource.file(turned).properties().orientation, .right)
        let turnedBack = try await ImageSource.file(turned).decode(maximumPixelDimension: 64)
        expectNoDifference([turnedBack.width, turnedBack.height], [32, 64])
        try original.rewrite(to: bare, removingLocation: true)
        let kept = try #require(try await ImageSource.file(bare).revision().metadata)
        expectNoDifference(CGImageMetadataCopyStringValueWithPath(kept, nil, "exif:GPSLatitude" as CFString) as String?, nil)
        expectNoDifference(CGImageMetadataCopyStringValueWithPath(kept, nil, "dc:title" as CFString) as String?, "Bridge")
    }

    @Test(.temporaryFolder) func anExportLeavesOutTheLocationAndFitsTheSizeItIsAskedFor() async throws {
        let revision = try RasterRevision(CIImage(cgImage: halves(width: 256, height: 128)), metadata: metadata(latitude: "52,30N"))
        let url = try TemporaryFolder.current.url.appending(path: "shared.jpg")
        try await revision.export(to: url, as: .init(longestSide: 64, metadata: .preserve(location: false)))
        let properties = try ImageSource.file(url).properties()
        expectNoDifference([properties.pixelWidth, properties.pixelHeight], [64, 32])
        let written = try await ImageSource.file(url).revision().metadata
        let latitude = written.flatMap { tags in CGImageMetadataCopyStringValueWithPath(tags, nil, "exif:GPSLatitude" as CFString) as String? }
        expectNoDifference(latitude, nil)
    }

    @Test(.temporaryFolder) func listsTheGainMapOfAnExportWithoutReadingIt() async throws {
        let space = try #require(CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3))
        let bright = try #require(CIColor(red: 4, green: 2, blue: 1, colorSpace: space))
        let revision = try RasterRevision(CIImage(color: bright).cropped(to: CGRect(x: 0, y: 0, width: 64, height: 64)), layout: .rgba16Float)
        let url = try TemporaryFolder.current.url.appending(path: "bright.heic")
        try await revision.export(to: url, as: .init(range: .isoGainMap()))
        #expect(try ImageSource.file(url).properties().auxiliaryKinds.contains(.isoGainMap))
    }
}
