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

private let codes = (0..<256).map { step in UInt16(255 * step + 97) }

private func texels<Value: BitwiseCopyable>(_ value: (UInt16) -> Value) -> Data {
    let row = codes.flatMap { code in [value(code), value(code), value(code), value(.max)] }
    return row.withUnsafeBytes { bytes in unsafe Data(bytes) }
}

private func shown(_ image: CGImage, in space: PixelColorSpace) async throws -> [SIMD4<Float>] {
    let picture = CIImage(cgImage: image)
    return try await CIContext(options: [.workingFormat: CIFormat.RGBAf.rawValue]).floatPixels(of: picture, in: picture.extent, colorSpace: space.cgColorSpace)
}

private func exifTags(in file: Data) -> Set<Int> {
    let mark = Data("Exif\0\0".utf8)
    let blocks = file.ranges(of: mark).map { range in Data(file[range.upperBound...]) }
    return Set(
        blocks.flatMap { block in
            let isLittle = block.starts(with: "II".utf8)
            func number(at offset: Int, _ count: Int) -> Int {
                let bytes = block.dropFirst(offset).prefix(count)
                return (isLittle ? Array(bytes.reversed()) : Array(bytes)).reduce(0) { value, byte in value << 8 | Int(byte) }
            }
            let directory = number(at: 4, 4)
            return (0..<number(at: directory, 2)).map { entry in number(at: directory + 2 + 12 * entry, 2) }
        })
}

private func tellsWhere(_ file: Data) -> Bool { exifTags(in: file).contains(0x8825) || file.range(of: Data("GPSLatitude".utf8)) != nil }

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.gpu, .temporaryFolder) struct ImageSourceTests {
    @Test(arguments: [UTType.png, .jpeg, .tiff]) func aCropOfAReducedPictureHoldsNoPixelBesideIt(type: UTType) async throws {
        let quarters = Raster<SIMD4<UInt8>>(width: 1_024, height: 512) { x, y in
            let level: UInt8 = (x < 512 ? 0 : 85) + (y < 256 ? 0 : 170)
            return SIMD4(level, level, level, 255)
        }
        let source = try ImageSource.data(quarters.image().encoded(as: .init(type: type, quality: 1)))
        let space = try #require(CGColorSpace(name: CGColorSpace.displayP3))
        let topRight = try await source.decode(longestSide: 32, in: CGRect(x: 512, y: 256, width: 512, height: 256), colorSpace: space)
        try Raster(topRight, in: CGColorSpace.displayP3).expect(matches: Raster(width: 32, height: 16) { _, _ in SIMD4(85, 85, 85, 255) }, within: 4)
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
    }

    @Test func anHDRPictureIsSharedWithItsHighlightsAndColorsAndWithoutItsPlace() async throws {
        let folder = try TemporaryFolder.current.url
        let (whole, exported, rewritten) = (folder.appending(path: "whole.jpg"), folder.appending(path: "exported.jpg"), folder.appending(path: "rewritten.jpg"))
        let space = try #require(CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3))
        let (light, green) = (SIMD4<Float>(4, 4, 4, 1), SIMD4<Float>(0, 0.6, 0, 1))
        let pixels = Raster(width: 64, height: 32) { x, _ in x < 32 ? light : green }.values.withUnsafeBytes { bytes in unsafe Data(bytes) }
        let picture = CIImage(bitmapData: pixels, bytesPerRow: 64 * 16, size: CGSize(width: 64, height: 32), format: .RGBAf, colorSpace: space).settingContentHeadroom(4)
        let revision = try RasterRevision(picture, metadata: .ofBridge(at: "52,30N"))
        func encoding(keepingPlace: Bool) -> ImageEncoding {
            ImageEncoding(quality: 1, range: .isoGainMap(base: CGColorSpace(name: CGColorSpace.displayP3)), metadata: .preserve(location: keepingPlace))
        }
        try await revision.export(to: whole, as: encoding(keepingPlace: true))
        try await revision.export(to: exported, as: encoding(keepingPlace: false))
        try ImageSource.file(whole).rewrite(to: rewritten, removingLocation: true)
        let files = [whole, exported, rewritten]
        let bytes = try files.map { file in try Data(contentsOf: file) }
        expectNoDifference(bytes.map(tellsWhere), [true, false, false])
        expectNoDifference(bytes.map { file in file.range(of: Data("Bridge".utf8)) != nil }, [true, true, true])
        expectNoDifference(bytes.map { file in "Display P3".data(using: .utf16BigEndian).flatMap { name in file.range(of: name) } != nil }, [true, true, true])
        expectNoDifference(try files.map { file in try ImageSource.file(file).properties().auxiliaryKinds.contains(.isoGainMap) }, [true, true, true])
        func colors(in file: URL) async throws -> [SIMD4<Float>] {
            let pixels = try await shown(ImageSource.file(file).decode(longestSide: 64, range: .edr(headroom: 4)), in: .extendedLinearDisplayP3)
            return [pixels[16].snapped(to: light, within: 0.4), pixels[48].snapped(to: green, within: 0.03)]
        }
        let read = try await [colors(in: whole), colors(in: exported), colors(in: rewritten)]
        expectNoDifference(read, Array(repeating: [light, green], count: read.count))
        let again = folder.appending(path: "again.jpg")
        try await ImageSource.file(whole).revision().export(to: again)
        expectNoDifference(try ImageSource.file(again).properties().auxiliaryKinds.contains(.isoGainMap), true)
        let shown = try await colors(in: again)
        expectNoDifference(shown, [light, green])
    }
}
