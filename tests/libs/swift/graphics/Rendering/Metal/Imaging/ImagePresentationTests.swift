internal import CoreGraphics
internal import CustomDump
internal import Fixtures
internal import ImagingLayout
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import ShadingLayout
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

    @Test func cutsAProjectedPictureByThePlanesOfItsScene() async throws {
        let device = try GPU.current.device
        let side = 8
        let color = SIMD4<UInt8>(0, 255, 0, 255)
        let picture = try device.texture(.rgba8, 2, 2) { _, _ in color }
        let lens = ProjectionParameters(
            kind: .orthographic, upright: 0, width: UInt32(side), height: UInt32(side), across: .clamp, down: .clamp, center: .zero, size: SIMD2(4, 4), hasDistortion: 0,
            distortion: LensDistortionParameters(), sweep: 0, focalRatio: 0, panini: .zero, alpha: 0)
        let identity = PackedFloat4x4(rows: (SIMD4(1, 0, 0, 0), SIMD4(0, 1, 0, 0), SIMD4(0, 0, 1, 0), SIMD4(0, 0, 0, 1)))
        var projection = ProjectedPresentationUniforms()
        projection.worldToClip = PackedFloat4x4(rows: (SIMD4(0.5, 0, 0, 0), SIMD4(0, 0.5, 0, 0), SIMD4(0, 0, 0.25, 0), SIMD4(0, 0, 0.5, 1)))
        projection.camera = CameraParameters(viewToWorld: identity, lens: lens)
        projection.sheetDepth = 1
        let output = try device.output(.rgba8, side, side)
        let pass = try ImagePresentation().projected(picture, into: output, projection: projection, cutBy: [SIMD4(1, 0, 0, -1), SIMD4(0, 1, 0, 0)])
        _ = try await Renderer.shared(for: device).run([pass])
        expectNoDifference(try output.raster(.rgba8), Raster(width: side, height: side) { x, y in x < 6 && y >= 4 ? color : .zero })
    }
}
