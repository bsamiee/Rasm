internal import CoreGraphics
internal import CustomDump
internal import Fixtures
internal import Foundation
internal import ImageIO
internal import Rendering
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

// --- [TESTS] ---------------------------------------------------------------------------

struct ImageSourceTests {
    @Test func eachFrameIsReadByItsIndex() async throws {
        let source = try file(widths: [8, 6])
        expectNoDifference(try [0, 1].map { index in try source.properties(at: index).pixelWidth }, [8, 6])
        let second = try await source.decode(maximumPixelDimension: 6, at: 1)
        expectNoDifference([second.width, second.height], [6, 4])
    }

    @Test(arguments: [-1, 1]) func aFrameTheFileLacksIsRefused(index: Int) throws {
        let source = try file(widths: [8])
        #expect(throws: RenderingError.unmet(.parameters)) { try source.properties(at: index) }
    }

    @Test func aThumbnailFitsItsLongestSide() async throws {
        let source = try file(widths: [8])
        let thumbnail = try await source.decode(maximumPixelDimension: 4)
        expectNoDifference([thumbnail.width, thumbnail.height], [4, 2])
        await #expect(throws: RenderingError.unmet(.parameters)) { _ = try await source.decode(maximumPixelDimension: 0) }
    }

    @Test(arguments: [(nil, 128), (.edr(headroom: 2), 256)] as [(DynamicRangeMode?, Int)]) func aPictureIsDecodedOnlyWhereAllOfItFitsItsBudget(range: DynamicRangeMode?, bytes: Int) async throws {
        let source = try file(widths: [8])
        _ = try await source.decode(maximumPixelDimension: 2, range: range, within: PixelBudget(bytes: bytes))
        let refusal = RenderingError.unmet(.capacity(32, limit: 31))
        await #expect(throws: refusal) { _ = try await source.decode(maximumPixelDimension: 2, range: range, within: PixelBudget(bytes: bytes - 1)) }
        await #expect(throws: refusal) { _ = try await source.revision(range: range, within: PixelBudget(bytes: bytes - 1)) }
    }

    @Test(arguments: [Data(), Data([0, 1, 2, 3])]) func bytesOfNoPictureAreUnreadable(bytes: Data) { #expect(throws: RenderingError.unreadableImage(nil)) { try ImageSource.data(bytes).properties() } }

    @Test(arguments: ["file:///missing/picture.png", "https://localhost/picture.png"]) func aFileThatIsNotOnThisMachineIsNamed(address: String) throws {
        let url = try #require(URL(string: address))
        #expect(throws: RenderingError.unreadableImage(url)) { try ImageSource.file(url).properties() }
    }

    @Test func aCancelledTaskDecodesNothing() async throws {
        let source = try file(widths: [8])
        let decoding = Task { () async throws -> CGImage in
            unsafe withUnsafeCurrentTask { task in unsafe task?.cancel() }
            return try await source.decode(maximumPixelDimension: 8)
        }
        await #expect(throws: RenderingError.cancelled) { _ = try await decoding.value }
    }
}
