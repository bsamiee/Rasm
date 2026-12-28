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

private func file(widths: [Int]) throws -> ImageSource {
    let bytes = NSMutableData()
    let destination = try #require(CGImageDestinationCreateWithData(bytes, UTType.tiff.identifier as CFString, widths.count, nil))
    try widths.forEach { width in try CGImageDestinationAddImage(destination, CGImage.drawn(width: width, height: 4), nil) }
    try #require(CGImageDestinationFinalize(destination))
    return .data(bytes as Data)
}

private let quarters = Raster<SIMD4<UInt8>>(width: 64, height: 32) { x, y in
    let level: UInt8 = (x < 32 ? 0 : 85) + (y < 16 ? 0 : 170)
    return SIMD4(level, level, level, 255)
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
        let source = try file(widths: [8, 6])
        expectNoDifference(try [0, 1].map { index in try source.properties(at: index).pixelWidth }, [8, 6])
        let second = try await source.decode(longestSide: 6, at: 1)
        expectNoDifference([second.width, second.height], [6, 4])
    }

    @Test(arguments: [-1, 1]) func aFrameTheFileLacksIsRefused(index: Int) throws {
        let source = try file(widths: [8])
        #expect(throws: RenderingError.unmet(.parameters)) { try source.properties(at: index) }
    }

    @Test func aThumbnailFitsItsLongestSide() async throws {
        let source = try file(widths: [8])
        let thumbnail = try await source.decode(longestSide: 4)
        expectNoDifference([thumbnail.width, thumbnail.height], [4, 2])
        await #expect(throws: RenderingError.unmet(.parameters)) { _ = try await source.decode(longestSide: 0) }
    }

    @Test(.temporaryFolder, arguments: [(.primary, [8]), (.index(1), [6]), (.all, [8, 6])] as [(ImageSource.Frames, [Int])]) func aCopyOfAFileHoldsTheFramesItIsAskedFor(
        frames: ImageSource.Frames, widths: [Int]
    ) async throws {
        let url = try TemporaryFolder.current.url.appending(path: "copy.tiff")
        try await file(widths: [8, 6]).writeOriginal(to: url, as: .tiff, frames: frames)
        let copy = ImageSource.file(url)
        expectNoDifference(try copy.properties().frameCount, widths.count)
        expectNoDifference(try widths.indices.map { index in try copy.properties(at: index).pixelWidth }, widths)
    }

    @Test(.temporaryFolder) func aPhotoWrittenInItsOwnFormatKeepsItsBytes() async throws {
        let photo = try quarters.image().encoded(as: .init(type: .jpeg, quality: 0.3))
        let url = try TemporaryFolder.current.url.appending(path: "copy.jpg")
        try await ImageSource.data(photo).writeOriginal(to: url, as: .jpeg)
        expectNoDifference(try Data(contentsOf: url), photo)
    }

    // --- [REFUSALS]

    @Test(arguments: [(nil, 128), (.edr(headroom: 2), 256)] as [(DynamicRangeMode?, Int)]) func aPictureIsDecodedOnlyWhereAllOfItFitsItsBudget(range: DynamicRangeMode?, bytes: Int) async throws {
        let source = try file(widths: [8])
        _ = try await source.decode(longestSide: 2, range: range, within: PixelBudget(bytes: bytes))
        let refusal = RenderingError.unmet(.capacity(32, limit: 31))
        await #expect(throws: refusal) { _ = try await source.decode(longestSide: 2, range: range, within: PixelBudget(bytes: bytes - 1)) }
        await #expect(throws: refusal) { _ = try await source.revision(range: range, within: PixelBudget(bytes: bytes - 1)) }
    }

    @Test func aPhotoCutShortIsKnownBeforeItIsOpened() throws {
        let photo = try quarters.image().encoded(as: .init(type: .jpeg))
        expectNoDifference(try [photo, photo.prefix(photo.count / 2)].map { bytes in try ImageSource.data(Data(bytes)).properties().isComplete }, [true, false])
    }

    @Test(arguments: [(nil, 0), ("+03:30", -12_600)] as [(String?, TimeInterval)]) func thePhotoSaysWhenItWasTaken(offset: String?, shift: TimeInterval) throws {
        let bytes = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(bytes, UTType.jpeg.identifier as CFString, 1, nil))
        var exif: [CFString: Any] = [kCGImagePropertyExifDateTimeOriginal: "2026:03:21 12:00:00"]
        exif[kCGImagePropertyExifOffsetTimeOriginal] = offset
        let tiff: [CFString: Any] = [kCGImagePropertyTIFFMake: "Maker", kCGImagePropertyTIFFModel: "Model"]
        try CGImageDestinationAddImage(destination, quarters.image(), [kCGImagePropertyExifDictionary: exif, kCGImagePropertyTIFFDictionary: tiff] as CFDictionary)
        try #require(CGImageDestinationFinalize(destination))
        let properties = try ImageSource.data(bytes as Data).properties(assuming: .gmt)
        expectNoDifference(properties.captured, Date(timeIntervalSince1970: 1_774_094_400 + shift))
        expectNoDifference(properties.camera, "Model")
    }

    @Test(arguments: [Data(), Data([0, 1, 2, 3])]) func bytesOfNoPictureAreMalformed(bytes: Data) {
        #expect(throws: RenderingError.refused(.init(.malformed, stating: "The data cannot be read as a picture"))) { try ImageSource.data(bytes).properties() }
    }

    @Test(arguments: ["file:///missing/picture.png", "https://localhost/picture.png"]) func aFileThatIsNotOnThisMachineIsNamed(address: String) throws {
        let url = try #require(URL(string: address))
        #expect(throws: RenderingError.refused(.init(.missing, stating: "picture.png cannot be read as a picture"))) { try ImageSource.file(url).properties() }
    }

    @Test func aCancelledTaskDecodesNothing() async throws {
        let source = try file(widths: [8])
        let decoding = Task { () async throws -> CGImage in
            unsafe withUnsafeCurrentTask { task in unsafe task?.cancel() }
            return try await source.decode(longestSide: 8)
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
        document.fill(CGRect(x: 0, y: 0, width: 50, height: 25))
        document.endPDFPage()
        document.closePDF()
        let page = try await Raster(ImageSource.data(file as Data).decode(longestSide: 1_000))
        let middle = try await Raster(ImageSource.data(file as Data).decode(longestSide: 100, in: CGRect(x: 25, y: 0, width: 50, height: 50)))
        let ink = { (x: Int, y: Int) in x < 0 && y >= 0 ? 0 : 255 }
        expectNoDifference([page.width, page.height, middle.width, middle.height], [1_000, 500, 100, 100])
        let around = [-1, 0].flatMap { x in [-1, 0].map { y in (x, y) } }
        expectNoDifference(around.map { x, y in Int(page[500 + x, 250 + y].x) }, around.map(ink))
        expectNoDifference(around.map { x, y in Int(middle[50 + x, 50 + y].x) }, around.map(ink))
    }

    // --- [METADATA]

    @Test(.temporaryFolder) func rewritingTagsLeavesThePixelsAsTheyWereStored() async throws {
        let original = try ImageSource.data(quarters.image().encoded(as: .init(type: .jpeg, metadata: .replace(.ofBridge(at: "52,30N")))))
        let folder = try TemporaryFolder.current.url
        let (turned, bare) = (folder.appending(path: "turned.jpg"), folder.appending(path: "bare.jpg"))
        try await original.rewrite(to: turned, .capture(orientation: .right))
        try await original.rewrite(to: bare, removingLocation: true)
        expectNoDifference(try ImageSource.file(turned).properties().orientation, .right)
        let shown = try await ImageSource.file(turned).decode(longestSide: 64)
        expectNoDifference(try levels(of: shown), [170, 0, 255, 85])
        let (before, after) = (try await original.decode(longestSide: 64), try await ImageSource.file(bare).decode(longestSide: 64))
        expectNoDifference(try Raster(after), try Raster(before))
        let kept = try tags(of: .file(bare))
        expectNoDifference(kept, [nil, "Bridge"])
    }

    @Test(.temporaryFolder) func anExportLeavesOutTheLocationAloneAndFitsTheSizeItIsAskedFor() async throws {
        let revision = try RasterRevision(CIImage(cgImage: quarters.image()), metadata: .ofBridge(at: "52,30N"))
        let url = try TemporaryFolder.current.url.appending(path: "shared.jpg")
        try await revision.export(to: url, as: .init(longestSide: 32, metadata: .preserve(location: false)), context: CIContext(options: [.useSoftwareRenderer: true]))
        let shared = try await ImageSource.file(url).decode(longestSide: 64)
        expectNoDifference([shared.width, shared.height], [32, 16])
        expectNoDifference(try levels(of: shared), [0, 85, 170, 255])
        let kept = try tags(of: .file(url))
        expectNoDifference(kept, [nil, "Bridge"])
    }
}
