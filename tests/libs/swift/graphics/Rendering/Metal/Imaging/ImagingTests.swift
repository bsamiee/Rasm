internal import CasePaths
internal import CoreGraphics
internal import CoreImage
internal import CustomDump
internal import Encoding
internal import Foundation
internal import Rendering
internal import TestSupport
internal import Testing
internal import UniformTypeIdentifiers

// --- [TESTS] ---------------------------------------------------------------------------

struct ImagePaletteTests {
    private static let whole = CGRect(x: 0, y: 0, width: 32, height: 32)

    private static func filled(_ color: SIMD3<Float>, opacity: Float = 1, over bounds: CGRect = whole) throws -> CIImage {
        let space = try #require(CGColorSpace(name: CGColorSpace.extendedLinearSRGB))
        let (red, green, blue) = (CGFloat(color.x), CGFloat(color.y), CGFloat(color.z))
        return CIImage(color: try #require(CIColor(red: red, green: green, blue: blue, alpha: CGFloat(opacity), colorSpace: space))).cropped(to: bounds)
    }

    @Test func colorsRankByTheAreaTheyCover() throws {
        let red = SIMD3<Float>(0.8, 0.05, 0.05)
        let blue = SIMD3<Float>(0.02, 0.1, 0.9)
        let picture = try Self.filled(blue, over: CGRect(x: 24, y: 0, width: 8, height: 32)).composited(over: Self.filled(red))
        let palette = try #require(try ImagePalette.extract(from: picture, count: 2))
        expectNoDifference(palette.swatches.map { $0.linearRGB.snapped(to: $0.linearRGB.x > $0.linearRGB.z ? red : blue, within: 0.02) }, [red, blue])
        expectNoDifference(palette.swatches.map { SIMD2($0.weight, 1).snapped(to: SIMD2($0.linearRGB.x > $0.linearRGB.z ? 0.75 : 0.25, 1), within: 0.02).x }, [0.75, 0.25])
    }

    @Test func partlyCoveredPicturesReportStraightColorWhateverTheirContext() throws {
        let color = SIMD3<Float>(0.2, 0.8, 0.4)
        let picture = try Self.filled(color, opacity: 0.5, over: CGRect(x: 0, y: 0, width: 16, height: 16)).composited(over: Self.filled(.zero, opacity: 0))
        let space = try #require(CGColorSpace(name: CGColorSpace.extendedLinearSRGB))
        try [nil, CIContext(options: [.useSoftwareRenderer: true, .workingColorSpace: space])].forEach { context in
            let palette = try #require(try ImagePalette.extract(from: picture, count: 3, context: context))
            expectNoDifference(palette.swatches.map { $0.linearRGB.snapped(to: color, within: 0x1p-7) }, [color])
            expectNoDifference(palette.swatches.map(\.weight), [1])
        }
    }

    @Test func picturesWithNothingToMeasureHaveNoPalette() throws {
        expectNoDifference(try ImagePalette.extract(from: Self.filled(.zero, opacity: 0)), nil)
        expectNoDifference(try ImagePalette.extract(from: .empty()), nil)
        #expect(throws: RenderingError(.unmet(.region))) { _ = try ImagePalette.extract(from: CIImage(color: CIColor.red)) }
    }
}

@Suite(.temporaryDirectory) struct ImageStreamExporterTests {
    @Test func stripsJoinInOrderDownToAnUnevenLastOne() async throws {
        let (width, band, bands) = (16, 57, 9)
        let height = band * bands
        let picture = (0..<bands).reduce(CIImage.empty()) { held, index in
            let gray = CGFloat(index * 28) / 255
            return CIImage(color: CIColor(red: gray, green: gray, blue: gray)).cropped(to: CGRect(x: 0, y: height - band * (index + 1), width: width, height: band)).composited(over: held)
        }
        let url = try #require(TemporaryDirectory.current).appending(path: "streamed.png")
        try ImageStreamExporter.export(RasterRevision(picture), to: url, layout: .rgba8, maximumStripBytes: width * StreamingPixelLayout.rgba8.bytesPerPixel * 64)
        let decoded = try await ImageThumbnail.file(url).decode(maximumPixelDimension: height).premultipliedRGBA8(in: CGColorSpace.displayP3)
        let expected = (0..<(width * height)).map { index in
            let gray = UInt8(index / width / band * 28)
            return SIMD4(gray, gray, gray, 255)
        }
        expectNoDifference(zip(decoded.pixels, expected).map { pixel, target in pixel.snapped(to: target, within: 1) }, expected)
    }

    @Test func aContextWithStraightOutputWritesTheSameTranslucentPicture() async throws {
        let picture = CIImage(color: CIColor(red: 0.8, green: 0.2, blue: 0.1, alpha: 0.5)).cropped(to: CGRect(x: 0, y: 0, width: 8, height: 8))
        let space = try #require(CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3))
        let folder = try #require(TemporaryDirectory.current)
        func written(_ name: String, _ context: CIContext?) async throws -> RGBA8Raster {
            let url = folder.appending(path: name)
            try ImageStreamExporter.export(RasterRevision(picture), to: url, context: context)
            return try await ImageThumbnail.file(url).decode(maximumPixelDimension: 8).premultipliedRGBA8(in: CGColorSpace.sRGB)
        }
        let expected = SIMD4<UInt8>(102, 26, 13, 128)
        let pictures = try await [written("premultiplied.png", nil), written("straight.png", CIContext(options: [.useSoftwareRenderer: true, .workingColorSpace: space, .outputPremultiplied: false]))]
        expectNoDifference(pictures.map { Set($0.pixels.map { $0.snapped(to: expected, within: 2) }) }, [[expected], [expected]])
    }

    @Test func refusedExportsLeaveNoFile() throws {
        let revision = try RasterRevision(CIImage(color: .white).cropped(to: CGRect(x: 0, y: 0, width: 64, height: 64)))
        let folder = try #require(TemporaryDirectory.current)
        try [folder.appending(path: "missing/out.png"), folder.appending(path: "bad.txt"), #require(URL(string: "https://example.com/export.png"))].forEach { url in
            let refusal = try #require(throws: RenderingError.self) { try ImageStreamExporter.export(revision, to: url) }
            #expect(refusal.reason.is(\.exportFailed))
        }
        #expect(throws: RenderingError(.unmet(.capacity(256, limit: 255)))) {
            try ImageStreamExporter.export(revision, to: folder.appending(path: "narrow.png"), layout: .rgba8, maximumStripBytes: 255)
        }
        #expect(throws: RenderingError(.unmet(.region))) { _ = try RasterRevision(CIImage(color: CIColor.red)) }
        expectNoDifference(try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil), [])
    }
}
