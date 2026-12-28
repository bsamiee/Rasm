internal import CoreImage
internal import Foundation
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import TestSupport
internal import Testing

@testable internal import Materials

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.gpu, .temporaryFolder) struct PictureCacheTests {
    private static func write(_ color: CIColor, to url: URL, modified: Date) throws {
        let image = CIImage(color: color).cropped(to: CGRect(x: 0, y: 0, width: 8, height: 4))
        try CIContext().writePNGRepresentation(of: image, to: url, format: .RGBA8, colorSpace: try #require(CGColorSpace(name: CGColorSpace.sRGB)))
        try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: url.path(percentEncoded: false))
    }

    @Test func aPictureIsDecodedAgainOnlyAfterItsFileChanged() async throws {
        let url = try TemporaryFolder.current.url.appending(component: "picture.png")
        let cache = try PictureCache(on: GPU.current.device)
        let source = PictureCache.Source(picture: .file(url))
        try Self.write(.red, to: url, modified: Date(timeIntervalSince1970: 1))
        let first = try await cache.picture(source)
        let again = try await cache.picture(source)
        try Self.write(.blue, to: url, modified: Date(timeIntervalSince1970: 2))
        let changed = try await cache.picture(source)
        #expect(again.texture === first.texture)
        #expect(changed.texture !== first.texture)
    }

    @Test func aPanoramaHoldsEveryLevel() async throws {
        let url = try TemporaryFolder.current.url.appending(component: "panorama.png")
        try Self.write(.white, to: url, modified: .now)
        let panorama = try await PictureCache(on: GPU.current.device).picture(PictureCache.Source(picture: .file(url), isMipmapped: true))
        #expect(panorama.texture.mipmapLevelCount == 4)
    }
}
