internal import CoreGraphics
internal import CustomDump
internal import Fixtures
internal import Imaging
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
        _ = try await Renderer.shared(for: device).run(
            present.passes(pictures[0], into: sheet, at: CGRect(x: 0, y: 0, width: 0.25, height: 0.5))
                + present.passes(pictures[1], into: sheet, at: CGRect(x: 0.5, y: 0.5, width: 0.5, height: 0.5), load: .load))
        let expected = Raster(width: 8, height: 4) { x, y in x < 2 && y < 2 ? colors[0] : x >= 4 && y >= 2 ? colors[1] : .zero }
        expectNoDifference(try sheet.raster(.rgba8), expected)
    }

    @Test func refusesAPlaceWithoutBounds() throws {
        let device = try GPU.current.device
        let (picture, sheet) = try (device.output(.rgba8, 2, 2), device.output(.rgba8, 8, 4))
        #expect(throws: RenderingError.unmet(.region)) { try ImagePresentation().passes(picture, into: sheet, at: .null) }
    }

    @Test func aHalfPlaneShowsThePictureOnOneSideOfItsEdgeAlone() async throws {
        let device = try GPU.current.device
        let picture = Raster<SIMD4<UInt8>>(width: 8, height: 2) { x, y in SIMD4(UInt8(30 * x), UInt8(200 * y), 90, 255) }
        let source = try device.texture(.rgba8, picture.width, picture.height) { x, y in picture[x, y] }
        let output = try device.output(.rgba8, picture.width, picture.height)
        let present = try ImagePresentation(halfPlane: Present_half_plane(start: SIMD2(0.25, 0), end: SIMD2(0.25, 1))).passes(source, into: output)
        _ = try await Renderer.shared(for: device).run(present)
        try output.raster(.rgba8).expect(matches: Raster(width: picture.width, height: picture.height) { x, y in x < 2 ? .zero : picture[x, y] }, within: 1)
    }

    @Test func keepsTheCoverageOfAnOverlayInStandardRange() async throws {
        let device = try GPU.current.device
        let source = try device.texture(.rgba8, 2, 2) { _, _ in SIMD4<UInt8>(50, 50, 50, 100) }
        let drawable = try ImagingQueue(device: device).makeTexture(width: 2, height: 2, role: .drawable, usage: [.renderTarget, .shaderRead])
        let output = try device.output(.rgba8, 2, 2)
        let present = ImagePresentation(blend: .disabled)
        _ = try await Renderer.shared(for: device).run(present.passes(source, into: drawable) + present.passes(drawable, into: output))
        expectNoDifference(try output.raster(.rgba8)[0, 0], SIMD4(50, 50, 50, 100))
    }

    @Test func cutsAProjectedPictureByThePlanesOfItsScene() async throws {
        let device = try GPU.current.device
        let side = 8
        let color = SIMD4<UInt8>(0, 255, 0, 255)
        let picture = try device.texture(.rgba8, 2, 2) { _, _ in color }
        let lens = metal_projection_parameters(
            kind: .orthographic, upright: 0, width: UInt32(side), height: UInt32(side), across: .clamp, down: .clamp, center: .zero, size: SIMD2(4, 4), has_distortion: 0,
            distortion: metal_lens_distortion_parameters(), sweep: 0, focal_ratio: 0, panini: .zero, alpha: 0)
        let identity = metal_packed_float4x4(rows: (SIMD4(1, 0, 0, 0), SIMD4(0, 1, 0, 0), SIMD4(0, 0, 1, 0), SIMD4(0, 0, 0, 1)))
        var projection = Present_projected_uniforms()
        projection.world_to_clip = metal_packed_float4x4(rows: (SIMD4(0.5, 0, 0, 0), SIMD4(0, 0.5, 0, 0), SIMD4(0, 0, 0.25, 0), SIMD4(0, 0, 0.5, 1)))
        projection.camera = metal_camera_parameters(view_to_world: identity, lens: lens)
        projection.sheet_depth = 1
        let output = try device.output(.rgba8, side, side)
        let passes = try ImagePresentation().projected(picture, into: output, projection: projection, cutBy: [SIMD4(1, 0, 0, -1), SIMD4(0, 1, 0, 0)])
        _ = try await Renderer.shared(for: device).run(passes)
        expectNoDifference(try output.raster(.rgba8), Raster(width: side, height: side) { x, y in x < 6 && y >= 4 ? color : .zero })
    }
}
