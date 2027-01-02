internal import Fixtures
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

    @Test func aHeldPresentationKeepsTheFirstIdentityThroughCancellationAndResize() async throws {
        let viewport = MaterialViewport()
        let studio = studio
        let device = try GPU.current.device
        let ring = try FrameRing(device: device)
        let quality = MaterialViewport.Quality(moving: 16, resting: 16, samples: 2)
        let sample = SIMD2(32, 32)
        let pose = try #require(try await shown([.face], width: 64, height: 64).pose)
        let camera = try #require(Camera(pose, aspect: 1))
        @Sendable func draw(_ object: UInt32, _ framing: MaterialViewport.Framing, side: Int = 64) async throws -> MaterialViewport.Picture {
            var plane = MaterialScene.Shape(.uniform(material_texel_unformed()), as: .plane)
            plane.object = object
            let shapes = [plane]
            let frames = Recorded<MaterialViewport.Picture>()
            try await viewport.draw(shapes, framing, by: studio, width: side, height: side, quality: quality, isIdentified: true) { frames.append($0) }
            return try #require(frames.elements.last)
        }
        var first: MaterialViewport.Picture? = try await draw(7, .pose(pose))
        #expect(first?.pose == pose)
        let initial = try #require(try await first?.selection(at: sample))
        #expect(initial.identity.object == 7)
        let meters = try #require(initial.depthInMeters)
        let buffer = try device.buffer(of: SIMD2<UInt32>.self, count: 1, options: .storageModeShared)
        let ticket = try await ring.commandQueue.held {
            let submission = try await ring.submit { [picture = first] graph throws(RenderingError) in
                let picture = try RenderingError.require(picture, or: .unavailable(.plan))
                graph.retain(picture)
                let ids = try RenderingError.require(picture.identities, or: .unavailable(.plan))
                let center = MTLRegionMake2D(sample.x, sample.y, 1, 1)
                try graph.encode([.copy(from: ids, region: center, to: buffer, bytesPerRow: MemoryLayout<SIMD2<UInt32>>.stride)])
            }
            first = nil
            let cancelled = Task {
                Task.cancelCurrent()
                return try await draw(8, .pose(pose))
            }
            await #expect(throws: RenderingError.cancelled) { try await cancelled.value }
            let resized = try await draw(9, .camera(camera), side: 48)
            #expect(resized.pose == nil)
            let current = try await draw(10, .camera(camera))
            let selection = try #require(try await current.selection(at: sample))
            #expect(selection.identity.object == 10)
            let depth = try #require(selection.depthInMeters)
            #expect(abs(depth - meters) < 1e-4)
            #expect(try await resized.selection(at: SIMD2(24, 24))?.identity.object == 9)
            return submission
        }
        _ = try await ticket.completion()
        #expect(try buffer.values(SIMD2<UInt32>.self, count: 1).first?.x == 7)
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
