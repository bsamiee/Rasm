internal import CoreGraphics
internal import CoreImage
internal import CustomDump
internal import Fixtures
internal import Imaging
internal import TestSupport
internal import Testing
internal import UniformTypeIdentifiers

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.gpu) struct ImageSourceTests {
    @Test(arguments: [UTType.png, .jpeg, .tiff]) func aCropOfAReducedPictureHoldsNoPixelBesideIt(type: UTType) async throws {
        let quarters = Raster<SIMD4<UInt8>>(width: 1_024, height: 512) { x, y in
            let level: UInt8 = (x < 512 ? 0 : 85) + (y < 256 ? 0 : 170)
            return SIMD4(level, level, level, 255)
        }
        let source = try ImageSource.data(quarters.image().encoded(as: .init(type: type, quality: 1)))
        let space = try #require(CGColorSpace(name: CGColorSpace.displayP3))
        let topRight = try await source.decode(maximumPixelDimension: 32, in: CGRect(x: 512, y: 256, width: 512, height: 256), colorSpace: space)
        try Raster(topRight, in: CGColorSpace.displayP3).expect(matches: Raster(width: 32, height: 16) { _, _ in SIMD4(85, 85, 85, 255) }, within: 4)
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
