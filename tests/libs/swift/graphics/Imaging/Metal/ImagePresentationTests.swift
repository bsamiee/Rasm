internal import CoreGraphics
internal import Fixtures
internal import Imaging
internal import ImagingLayout
@unsafe @preconcurrency internal import Metal
internal import ParametersLayout
internal import Rendering
internal import ShadingLayout
internal import TestSupport
internal import Testing

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.gpu) struct ImagePresentationTests {
    private let device: any MTLDevice

    init() throws { device = try GPU.current.device }

    @Test func drawsPicturesIntoPartsOfOneSheet() async throws {
        let colors = [SIMD4<UInt8>(255, 0, 0, 255), SIMD4<UInt8>(0, 0, 255, 255)]
        let pictures = try colors.map { color in try device.texture(.rgba8, 2, 2) { _, _ in color } }
        let sheet = try device.output(.rgba8, 8, 4)
        let present = ImagePresentation()
        _ = try await Renderer.shared(for: device).run(
            present.passes(pictures[0], into: sheet, at: CGRect(x: 0, y: 0, width: 0.25, height: 0.5))
                + present.passes(pictures[1], into: sheet, at: CGRect(x: 0.5, y: 0.5, width: 0.5, height: 0.5), load: .load))
        let expected = Raster(width: 8, height: 4) { x, y in x < 2 && y < 2 ? colors[0] : x >= 4 && y >= 2 ? colors[1] : .zero }
        try sheet.raster(.rgba8).expect(matches: expected)
    }

    @Test func refusesAPlaceWithoutBounds() throws {
        let (picture, sheet) = try (device.output(.rgba8, 2, 2), device.output(.rgba8, 8, 4))
        #expect(throws: RenderingError.unmet(.region)) { try ImagePresentation().passes(picture, into: sheet, at: .null) }
    }

    @Test func aHalfPlaneShowsThePictureOnOneSideOfItsEdgeAlone() async throws {
        let picture = Raster<SIMD4<UInt8>>(width: 8, height: 2) { x, y in SIMD4(UInt8(30 * x), UInt8(200 * y), 90, 255) }
        let source = try device.texture(.rgba8, picture)
        let output = try device.output(.rgba8, picture.width, picture.height)
        let present = try ImagePresentation(halfPlane: imaging_present_half_plane(start: SIMD2(0.25, 0), end: SIMD2(0.25, 1))).passes(source, into: output)
        _ = try await Renderer.shared(for: device).run(present)
        try output.raster(.rgba8).expect(matches: picture.map { x, _, pixel in x < 2 ? .zero : pixel }, within: 1)
    }

    @Test func keepsTheCoverageOfAnOverlayInStandardRange() async throws {
        let overlay = Raster(width: 2, height: 2) { _, _ in SIMD4<UInt8>(50, 50, 50, 100) }
        let source = try device.texture(.rgba8, overlay)
        let drawable = try ImagingQueue(device: device).makeTexture(width: overlay.width, height: overlay.height, role: .drawable, usage: [.renderTarget, .shaderRead])
        let output = try device.output(.rgba8, overlay.width, overlay.height)
        let present = ImagePresentation(blend: .disabled)
        _ = try await Renderer.shared(for: device).run(present.passes(source, into: drawable) + present.passes(drawable, into: output))
        try output.raster(.rgba8).expect(matches: overlay)
    }

    @Test func cutsAProjectedPictureByThePlanesOfItsScene() async throws {
        let side = 8
        let color = SIMD4<UInt8>(0, 255, 0, 255)
        let picture = try device.texture(.rgba8, 2, 2) { _, _ in color }
        let lens = shading_camera_lens(kind: .orthographic, width: UInt32(side), height: UInt32(side), center: .zero, size: SIMD2(4, 4), factor: 0, sweep: 0, panini: .zero, distortion: .init())
        let identity = packed_float4x4(rows: (SIMD4(1, 0, 0, 0), SIMD4(0, 1, 0, 0), SIMD4(0, 0, 1, 0), SIMD4(0, 0, 0, 1)))
        var projection = imaging_present_projected_uniforms()
        projection.world_to_clip = packed_float4x4(rows: (SIMD4(0.5, 0, 0, 0), SIMD4(0, 0.5, 0, 0), SIMD4(0, 0, 0.25, 0), SIMD4(0, 0, 0.5, 1)))
        projection.camera = shading_camera_pose(view_to_world: identity, lens: lens)
        projection.sheet_depth = 1
        let output = try device.output(.rgba8, side, side)
        let passes = try ImagePresentation().projected(picture, into: output, projection: projection, cutBy: [SIMD4(1, 0, 0, -1), SIMD4(0, 1, 0, 0)])
        _ = try await Renderer.shared(for: device).run(passes)
        try output.raster(.rgba8).expect(matches: Raster(width: side, height: side) { x, y in x < 6 && y >= 4 ? color : .zero })
    }
}
