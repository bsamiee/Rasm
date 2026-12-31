internal import CoreGraphics
internal import CoreImage
internal import CustomDump
internal import Fixtures
internal import Foundation
internal import ImageIO
internal import Imaging
@unsafe @preconcurrency internal import Metal
internal import TestSupport
internal import Testing
internal import UniformTypeIdentifiers

// --- [FIXTURES] ------------------------------------------------------------------------

private let codes: [UInt16] = (0..<254).map { step in UInt16(255 * step + 97) } + [65_534, 65_535]

private func texels<Value: BitwiseCopyable>(_ value: (UInt16) -> Value) -> Data {
    let row = codes.flatMap { code in [value(code), value(code), value(code), value(.max)] }
    return row.withUnsafeBytes { bytes in unsafe Data(bytes) }
}

private func shown(_ image: CGImage, in space: PixelColorSpace) async throws -> [SIMD4<Float>] {
    let picture = CIImage(cgImage: image)
    return try await CIContext(options: [.workingFormat: CIFormat.RGBAf.rawValue]).floatPixels(of: picture, in: picture.extent, colorSpace: space.cgColorSpace)
}

private func tellsWhere(_ file: Data) -> Bool {
    let marks = [Data("GPSLatitude".utf8), Data([0x88, 0x25, 0, 4, 0, 0, 0, 1]), Data([0x25, 0x88, 4, 0, 1, 0, 0, 0])]
    return marks.contains { mark in file.contains(mark) }
}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.gpu, .temporaryFolder) struct ImageSourceTests {
    @Test(arguments: [UTType.png, .jpeg, .tiff], [(0, 85), (256, 255)] as [(Int, UInt8)]) func aCropOfAReducedPictureIsMeasuredFromItsTopAndHoldsNoPixelBesideIt(
        type: UTType, half: (top: Int, level: UInt8)
    ) async throws {
        let quarters = Raster<SIMD4<UInt8>>(width: 1_024, height: 512) { x, y in
            let level: UInt8 = (x < 512 ? 0 : 85) + (y < 256 ? 0 : 170)
            return SIMD4(level, level, level, 255)
        }
        let source = try ImageSource.data(quarters.image().encoded(as: .init(type: type, quality: 1)))
        let space = try #require(CGColorSpace(name: CGColorSpace.displayP3))
        let right = try await source.decode(longestSide: 32, in: CGRect(x: 512, y: half.top, width: 512, height: 256), colorSpace: space)
        try Raster(right, in: CGColorSpace.displayP3).expect(matches: Raster(width: 32, height: 16) { _, _ in SIMD4(half.level, half.level, half.level, 255) }, within: 4)
    }

    @Test(
        arguments: [
            (.rgba16Unorm, .displayP3, texels { code in code }, "png"), (.rgba16Unorm, .displayP3, texels { code in code }, "tiff"),
            (.rgba32Float, .extendedLinearDisplayP3, texels { code in Float(code) / 65_535 }, "tiff")
        ] as [(MTLPixelFormat, PixelColorSpace, Data, String)]) func aDeepPictureKeepsItsLevelsWhenItIsOpenedAndExportedAgain(
            format: MTLPixelFormat, space: PixelColorSpace, pixels: Data, type: String
        ) async throws
    {
        let folder = try TemporaryFolder.current.url
        let (scan, copy) = (folder.appending(path: "scan.\(type)"), folder.appending(path: "copy.\(type)"))
        let snapshot = try RasterSnapshot(pixelWidth: codes.count, pixelHeight: 1, pixelFormat: format, colorSpace: space.cgColorSpace, tiles: [TileCoordinate(x: 0, y: 0): pixels])
        try await snapshot.revision().export(to: scan)
        try await ImageSource.file(scan).revision().export(to: copy)
        let file = try #require(CGImageSourceCreateWithURL(copy as CFURL, nil))
        let image = try #require(CGImageSourceCreateImageAtIndex(file, 0, [kCGImageSourceShouldAllowFloat: true] as CFDictionary))
        let expected = codes.map { code in SIMD4(SIMD3(repeating: Float(code) / 65_535), 1) }
        let read = try await shown(image, in: space)
        expectNoDifference(zip(read, expected).map { pixel, level in pixel.snapped(to: level, within: 3 / 65_535) }, expected)
        #expect(read[254].x < read[255].x, "The last two codes share a half")
    }

    @Test func anHDRPictureIsSharedWithItsHighlightsAndColorsAndWithoutItsPlace() async throws {
        let folder = try TemporaryFolder.current.url
        let files = ["whole", "exported", "rewritten", "again"].map { name in folder.appending(path: "\(name).jpg") }
        let space = try #require(CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3))
        let (light, green) = (SIMD4<Float>(4, 4, 4, 1), SIMD4<Float>(0, 0.6, 0, 1))
        let pixels = Raster(width: 64, height: 32) { x, _ in x < 32 ? light : green }.values.withUnsafeBytes { bytes in unsafe Data(bytes) }
        let picture = CIImage(bitmapData: pixels, bytesPerRow: 64 * 16, size: CGSize(width: 64, height: 32), format: .RGBAf, colorSpace: space).settingContentHeadroom(4)
        let revision = try RasterRevision(picture, metadata: .ofBridge(at: "52,30N"))
        func encoding(keepingPlace: Bool) -> ImageEncoding {
            ImageEncoding(quality: 1, range: .isoGainMap(base: CGColorSpace(name: CGColorSpace.displayP3)), metadata: .preserve(location: keepingPlace))
        }
        try await revision.export(to: files[0], as: encoding(keepingPlace: true))
        try await revision.export(to: files[1], as: encoding(keepingPlace: false))
        try await ImageSource.file(files[0]).rewrite(to: files[2], removingLocation: true)
        try await ImageSource.file(files[0]).revision().export(to: files[3])
        expectNoDifference(try files.map { file in try tellsWhere(Data(contentsOf: file)) }, [true, false, false, true])
        expectNoDifference(try files.map { file in try ImageSource.file(file).properties().auxiliaryKinds.contains(.isoGainMap) }, Array(repeating: true, count: files.count))
        func colors(in file: URL) async throws -> [SIMD4<Float>] {
            let pixels = try await shown(ImageSource.file(file).decode(longestSide: 64, range: .edr(headroom: 4)), in: .extendedLinearDisplayP3)
            return [pixels[16].snapped(to: light, within: 0.4), pixels[48].snapped(to: green, within: 0.03)]
        }
        let read = try await [colors(in: files[0]), colors(in: files[1]), colors(in: files[2]), colors(in: files[3])]
        expectNoDifference(read, Array(repeating: [light, green], count: files.count))
    }
}
