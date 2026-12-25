internal import CoreGraphics
internal import CustomDump
internal import Fixtures
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import TestSupport
internal import Testing

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.gpu) struct ImagePresentationTests {
    @Test func drawsPicturesIntoPartsOfOneSheet() async throws {
        let device = try GPU.current.device
        let colors = [SIMD4<UInt8>(255, 0, 0, 255), SIMD4<UInt8>(0, 0, 255, 255)]
        let pictures = try colors.map { color in try device.texture(.rgba8, 2, 2) { _, _ in color } }
        let sheet = try device.output(.rgba8, 8, 4)
        let present = ImagePresentation()
        _ = try await Renderer.shared(for: device).run([
            present.pass(pictures[0], into: sheet, at: CGRect(x: 0, y: 0, width: 0.25, height: 0.5)),
            present.pass(pictures[1], into: sheet, at: CGRect(x: 0.5, y: 0.5, width: 0.5, height: 0.5), load: .load)
        ])
        let expected = Raster(width: 8, height: 4) { x, y in x < 2 && y < 2 ? colors[0] : x >= 4 && y >= 2 ? colors[1] : .zero }
        expectNoDifference(try sheet.raster(.rgba8), expected)
    }

    @Test func refusesAPlaceWithoutBounds() throws {
        let device = try GPU.current.device
        let (picture, sheet) = try (device.output(.rgba8, 2, 2), device.output(.rgba8, 8, 4))
        #expect(throws: RenderingError.unmet(.region)) { try ImagePresentation().pass(picture, into: sheet, at: .null) }
    }
}
