internal import AppKit
internal import CoreGraphics
internal import CustomDump
internal import Fixtures
internal import Foundation
internal import Imaging
internal import Rendering
internal import TestSupport
internal import Testing

@testable internal import Canvas

// --- [TESTS] ---------------------------------------------------------------------------

struct ImageInteractionTests {
    @MainActor @Test func aPictureMovedAndScaledPastItsViewIsStatedInPartsOfThatView() {
        let view = ImageInteractionView()
        view.placement = CGRect(x: -100, y: 25, width: 400, height: 200)
        expectNoDifference(view.contentsRect(for: view.overlay), CGRect(x: 0, y: 0, width: 1, height: 1))
        view.setFrameSize(CGSize(width: 200, height: 100))
        expectNoDifference(view.contentsRect(for: view.overlay), CGRect(x: -0.5, y: view.overlay.isFlipped ? 0.25 : -1.25, width: 2, height: 2))
    }

    @Test(arguments: [(127.0, 128), (128.0, 128), (CGFloat(128).nextUp, 182), (256.0, 256)] as [(CGFloat, Int)]) func pixelBucketsResolveExactHalfOctaves(desired: CGFloat, expected: Int) {
        let bucket = ImagePixelBucket.resolve(endpointSize: CGSize(width: desired, height: desired), displayScale: 1)
        expectNoDifference(bucket.maximumPixelDimension, expected)
    }

    @Test func pixelBucketCapsToNaturalAndAllowedDimensions() {
        let capped = ImagePixelBucket.resolve(endpointSize: CGSize(width: 200, height: 200), displayScale: 2, naturalPixelSize: CGSize(width: 40, height: 20), maximumAllowedDimension: 32)
        expectNoDifference(capped.maximumPixelDimension, 32)
        expectNoDifference(capped.targetPixelSize, CGSize(width: 32, height: 16))
    }

    // --- [THUMBNAILS]

    private static func picture(_ color: SIMD4<UInt8>) throws -> Data { try Raster(width: 2, height: 2, values: Array(repeating: color, count: 4)).image().encoded() }

    @Test(.temporaryFolder) func aFileReplacedUnderItsNameIsAnotherPicture() async throws {
        let file = try TemporaryFolder.current.url.appending(path: "sample.png")
        try Self.picture(SIMD4(255, 0, 0, 255)).write(to: file, options: .atomic)
        let (shown, waiting) = (ThumbnailRequest(.file(file), maximumPixelDimension: 16), ThumbnailRequest(.file(file), maximumPixelDimension: 32))
        #expect(shown.sourceFamily.isCurrent)
        let decoded = try await shown.picture()
        expectNoDifference([decoded.pixels.width, decoded.pixels.height], [2, 2])

        try Self.picture(SIMD4(0, 0, 255, 255)).write(to: file, options: .atomic)
        let replacement = ThumbnailRequest(.file(file), maximumPixelDimension: 16)
        #expect(!shown.sourceFamily.isCurrent)
        #expect(replacement.sourceFamily.isCurrent)
        #expect(replacement.sourceFamily != shown.sourceFamily)
        await #expect(throws: RenderingError.cancelled) { try await waiting.picture() }
    }

    @Test(.temporaryFolder) func aFileWithoutAVersionIsReadAnewForEachRequest() throws {
        let missing = try TemporaryFolder.current.url.appending(path: "missing.png")
        let requests = (0..<2).map { _ in ThumbnailRequest(.file(missing), maximumPixelDimension: 16) }
        #expect(!requests[0].sourceFamily.isReusable)
        #expect(requests[0].sourceFamily != requests[1].sourceFamily)
    }

    @Test func equalDataIsOneRequest() throws {
        let data = try Self.picture(SIMD4(255, 0, 0, 255))
        let requests = [data, Data(Array(data))].map { data in ThumbnailRequest(.data(data), maximumPixelDimension: 16) }
        expectNoDifference(requests[0], requests[1])
        #expect(requests[0].sourceFamily.isReusable)
    }
}
