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
internal import UniformTypeIdentifiers

// --- [FIXTURES] ------------------------------------------------------------------------

private let quarters = Raster<SIMD4<UInt8>>(width: 64, height: 32) { x, y in
    let level: UInt8 = (x < 32 ? 0 : 85) + (y < 16 ? 0 : 170)
    return SIMD4(level, level, level, 255)
}

private let frame = (width: 8, height: 4)

private func file(widths: [Int] = [frame.width]) throws -> ImageSource {
    let bytes = NSMutableData()
    let destination = try #require(CGImageDestinationCreateWithData(bytes, UTType.tiff.identifier as CFString, widths.count, nil))
    try widths.forEach { width in try CGImageDestinationAddImage(destination, CGImage.drawn(width: width, height: frame.height), nil) }
    try #require(CGImageDestinationFinalize(destination))
    return .data(bytes as Data)
}

private func levels(of image: CGImage) throws -> [UInt8] {
    let pixels = try Raster(image)
    let (left, right, top, bottom) = (pixels.width / 4, 3 * pixels.width / 4, pixels.height / 4, 3 * pixels.height / 4)
    return [(left, top), (right, top), (left, bottom), (right, bottom)].map { x, y in UInt8((Double(pixels[x, y].x) / 85).rounded()) * 85 }
}

private func tags(of source: ImageSource) throws -> [String?] {
    let metadata = try #require(try source.metadata())
    return ["exif:GPSLatitude", "dc:title"].map { path in CGImageMetadataCopyStringValueWithPath(metadata, nil, path as CFString) as String? }
}

// --- [TESTS] ---------------------------------------------------------------------------

struct ImageSourceTests {

    // --- [FRAMES]

    @Test func eachFrameIsReadByItsIndex() async throws {
        let widths = [frame.width, 6]
        let source = try file(widths: widths)
        expectNoDifference(try widths.indices.map { index in try source.properties(at: index).pixelWidth }, widths)
        let second = try await source.decode(longestSide: widths[1], at: 1)
        expectNoDifference([second.width, second.height], [widths[1], frame.height])
    }

    @Test(arguments: [-1, 1]) func aFrameTheFileLacksIsRefused(index: Int) throws {
        let source = try file()
        #expect(throws: RenderingError.unmet(.parameters)) { try source.properties(at: index) }
    }

    @Test func aThumbnailFitsItsLongestSide() async throws {
        let source = try file()
        let thumbnail = try await source.decode(longestSide: 4)
        expectNoDifference([thumbnail.width, thumbnail.height], [4, 2])
        await #expect(throws: RenderingError.unmet(.parameters)) { _ = try await source.decode(longestSide: 0) }
    }

    @Test(.temporaryFolder) func aPhotoWrittenInItsOwnFormatKeepsItsBytes() async throws {
        let photo = try quarters.image().encoded(as: .init(type: .jpeg, quality: 0.3))
        let url = try TemporaryFolder.current.url.appending(path: "copy.jpg")
        try await ImageSource.data(photo).writeOriginal(to: url, as: .jpeg)
        expectNoDifference(try Data(contentsOf: url), photo)
    }

    // --- [REFUSALS]

    @Test(arguments: [(DynamicRangeMode?.none, MemoryLayout<SIMD4<UInt8>>.stride), (.edr(headroom: 2), MemoryLayout<SIMD4<Float16>>.stride)]) func aPictureIsDecodedOnlyWhereAllOfItFitsItsBudget(
        range: DynamicRangeMode?, bytesPerPixel: Int
    ) async throws {
        let source = try file()
        let pixels = frame.width * frame.height
        let bytes = pixels * bytesPerPixel
        _ = try await source.decode(longestSide: 2, range: range, within: PixelBudget(bytes: bytes))
        let short = PixelBudget(bytes: bytes - 1)
        let refusal = RenderingError.unmet(.capacity(pixels, limit: pixels - 1))
        await #expect(throws: refusal) { _ = try await source.decode(longestSide: 2, range: range, within: short) }
        await #expect(throws: refusal) { _ = try await source.revision(range: range, within: short) }
    }

    @Test func aPhotoCutShortIsKnownBeforeItIsOpened() throws {
        let photo = try quarters.image().encoded(as: .init(type: .jpeg))
        expectNoDifference(try [photo, photo.prefix(photo.count / 2)].map { bytes in try ImageSource.data(Data(bytes)).properties().isComplete }, [true, false])
    }

    @Test(arguments: [Data(), Data([0, 1, 2, 3])]) func bytesOfNoPictureAreMalformed(bytes: Data) {
        #expect(throws: RenderingError.refused(.init(.malformed, stating: "The data cannot be read as a picture"))) { try ImageSource.data(bytes).properties() }
    }

    @Test(arguments: ["file:///missing/picture.png", "https://localhost/picture.png"]) func aFileThatIsNotOnThisMachineIsNamed(address: String) throws {
        let url = try #require(URL(string: address))
        #expect(throws: RenderingError.refused(.init(.missing, stating: "picture.png cannot be read as a picture"))) { try ImageSource.file(url).properties() }
    }

    @Test func aCancelledTaskDecodesNothing() async throws {
        let source = try file()
        let decoding = Task { () async throws -> CGImage in
            Task.cancelCurrent()
            return try await source.decode(longestSide: frame.width)
        }
        await #expect(throws: RenderingError.cancelled) { _ = try await decoding.value }
    }

    // --- [DOCUMENTS]

    @Test func aPageIsDrawnAtTheSizeAskedForInPlaceOfItsPoints() async throws {
        let file = NSMutableData()
        var paper = CGRect(x: 0, y: 0, width: 100, height: 50)
        let consumer = try #require(CGDataConsumer(data: file))
        let document = try #require(unsafe CGContext(consumer: consumer, mediaBox: &paper, nil))
        document.beginPDFPage(nil)
        document.fill(CGRect(x: 0, y: 0, width: paper.midX, height: paper.midY))
        document.endPDFPage()
        document.closePDF()
        let source = ImageSource.data(file as Data)
        let page = try await Raster(source.decode(longestSide: 1_000))
        let middle = try await Raster(source.decode(longestSide: 100, in: paper.insetBy(dx: paper.width / 4, dy: 0)))
        expectNoDifference([page.width, page.height, middle.width, middle.height], [1_000, 500, 100, 100])
        let around = [-1, 0].flatMap { x in [-1, 0].map { y in (x, y) } }
        let ink = around.map { x, y in x < 0 && y >= 0 ? UInt8.min : .max }
        [page, middle].forEach { image in expectNoDifference(around.map { x, y in image[image.width / 2 + x, image.height / 2 + y].x }, ink) }
    }

    // --- [METADATA]

    @Test(arguments: [(nil, 0), ("+03:30", -12_600)] as [(String?, TimeInterval)]) func thePhotoSaysWhenItWasTaken(offset: String?, shift: TimeInterval) throws {
        let bytes = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(bytes, UTType.jpeg.identifier as CFString, 1, nil))
        var exif: [CFString: Any] = [kCGImagePropertyExifDateTimeOriginal: "2026:03:21 12:00:00"]
        exif[kCGImagePropertyExifOffsetTimeOriginal] = offset
        try CGImageDestinationAddImage(destination, quarters.image(), [kCGImagePropertyExifDictionary: exif] as CFDictionary)
        try #require(CGImageDestinationFinalize(destination))
        expectNoDifference(try ImageSource.data(bytes as Data).properties(assuming: .gmt).captured, Date(timeIntervalSince1970: 1_774_094_400 + shift))
    }

    @Test(.temporaryFolder) func rewritingTagsLeavesThePixelsAsTheyWereStored() async throws {
        let original = try ImageSource.data(quarters.image().encoded(as: .init(type: .jpeg, metadata: .replace(.ofBridge(at: "52,30N")))))
        let folder = try TemporaryFolder.current.url
        let (turned, bare) = (folder.appending(path: "turned.jpg"), folder.appending(path: "bare.jpg"))
        try await original.rewrite(to: turned, .capture(orientation: .right))
        try await original.rewrite(to: bare, removingLocation: true)
        expectNoDifference(try ImageSource.file(turned).properties().orientation, .right)
        let shown = try await ImageSource.file(turned).decode(longestSide: quarters.width)
        expectNoDifference(try levels(of: shown), [170, 0, 255, 85])
        let (before, after) = (try await original.decode(longestSide: quarters.width), try await ImageSource.file(bare).decode(longestSide: quarters.width))
        expectNoDifference(try Raster(after), try Raster(before))
        let kept = try tags(of: .file(bare))
        expectNoDifference(kept, [nil, "Bridge"])
    }

    @Test(.temporaryFolder) func anExportLeavesOutTheLocationAloneAndFitsTheSizeItIsAskedFor() async throws {
        let revision = try RasterRevision(CIImage(cgImage: quarters.image()), metadata: .ofBridge(at: "52,30N"))
        let url = try TemporaryFolder.current.url.appending(path: "shared.jpg")
        try await revision.export(to: url, as: .init(longestSide: 32, metadata: .preserve(location: false)), context: CIContext(options: [.useSoftwareRenderer: true]))
        let shared = try await ImageSource.file(url).decode(longestSide: quarters.width)
        expectNoDifference([shared.width, shared.height], [32, 16])
        expectNoDifference(try levels(of: shared), [0, 85, 170, 255])
        let kept = try tags(of: .file(url))
        expectNoDifference(kept, [nil, "Bridge"])
    }
}
