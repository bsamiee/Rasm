internal import MaterialsLayout
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import ShadingLayout
internal import TestSupport
internal import Testing
internal import simd

@testable internal import Materials

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.gpu) struct MaterialViewportTests {
    private let studio: Studio

    init() throws { studio = try Studio(in: .built(for: GPU.current.queue)) }

    private func shown(
        _ views: [material_view], of shape: MaterialScene.Shape = .init(.uniform(material_texel_unformed()), as: .plane), width: Int, height: Int
    ) async throws -> MaterialViewport.Picture {
        let latest = Recorded<MaterialViewport.Picture>()
        let quality = MaterialViewport.Quality(moving: 16, resting: 16, samples: 2)
        try await MaterialViewport().draw([shape], .views(views), by: studio, width: width, height: height, quality: quality) { picture in latest.append(picture) }
        let picture = try #require(latest.elements.last)
        #expect([picture.texture.width, picture.texture.height] == [width, height])
        return picture
    }

    // --- [POSES]

    @Test(arguments: [false, true], [false, true]) func anObliqueViewIsHandedOnAsThePoseThatDrewIt(isTilted: Bool, isSolid: Bool) async throws {
        let form: MaterialScene.Shape.Form =
            switch (isSolid, studio.library.drawsScenes) {
            case (true, false): try Test.cancel("A cube needs ray tracing")
            case (true, true): .cube
            case (false, _): .plane
            }
        var view = material_view.corner
        (view.distance, view.share, view.up.x) = (0, 0.75, isTilted ? 1 : 0)
        var shape = MaterialScene.Shape(.uniform(material_texel_unformed()), as: form)
        (shape.center, shape.size) = (SIMD3(2, -1, 3), SIMD2(3, 2))
        let scene = try await MaterialScene([shape], in: studio.library)
        #expect(scene.bounds.center != .zero)
        let (width, height) = (96, 64)
        let picture = try await shown([view], of: shape, width: width, height: height)
        let camera = scene.shot(view, aspect: Float(width) / Float(height)).view.camera
        let (eye, up) = (SIMD3<Double>(simd_make_float3(camera.view_to_world.rows.3)), SIMD3<Double>(simd_make_float3(camera.view_to_world.rows.1)))
        let pose = try #require(picture.pose)
        #expect(picture.isFinished)
        #expect(pose.target == scene.bounds.center)
        #expect(pose.lens == CameraLens(camera.lens))
        #expect(simd_distance(pose.eye, eye) <= 8 * Double(Float.ulpOfOne) * simd_length(eye))
        #expect(simd_distance(pose.up, up) <= 8 * Double(Float.ulpOfOne))
    }

    // --- [LIGHT]

    @Test func aStudioThatLosesALampKeepsItsMapsAndLeavesItsEarlierSourcesWhole() async throws {
        let earlier = studio.sources
        try #require(!earlier.lamps.isEmpty)
        try await studio.edit(Array(earlier.lamps.dropLast()), in: earlier.surroundings)
        let later = studio.sources
        #expect(later.revision == earlier.revision + 1)
        #expect(later.lamps.count == earlier.lamps.count - 1)
        let (before, after) = (try earlier.environment, try later.environment)
        #expect(after.radiance === before.radiance)
        #expect(after.filtered === before.filtered)
    }

    // --- [SHEETS]

    @Test func aSheetOfViewsHasNoPose() async throws {
        let picture = try await shown([.face, .grazing], width: 128, height: 64)
        #expect(picture.pose == nil)
    }

    @Test(arguments: [([.face, .grazing, .corner], 1_001, 64), ([], 64, 64), ([.face], 64, 0)] as [([material_view], Int, Int)]) func aSizeItsViewsCannotShareIsRefused(
        views: [material_view], width: Int, height: Int
    ) async { await #expect(throws: RenderingError.unmet(.parameters)) { try await shown(views, width: width, height: height) } }

    @Test func aPictureNoTextureCanHoldIsRefusedByItsLongestSide() async throws {
        let limit = try GPU.current.device.maximumTexture2DExtent
        await #expect(throws: RenderingError.unmet(.capacity(.max, limit: limit))) { try await shown([.face], width: 64, height: .max) }
    }
}
