internal import Fixtures
internal import Imaging
@unsafe @preconcurrency internal import Metal
internal import ReconstructionLayout
internal import Rendering
internal import TestSupport
internal import Testing
internal import simd

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.gpu) struct ViewReconstructionTests {
    @Test func aStillViewIsTheMeanOfItsSamplesAndAMovedSurfaceStartsAgain() async throws {
        let device = try GPU.current.device
        let colors: [Float] = [0.25, 1, 0.5]
        let camera = try #require(Camera(clipFromScene: matrix_identity_float4x4))
        let depths = try [Float(0.2), 0.9].map { moved in try device.texture(.r32, 2, 1) { x, _ in x == 0 ? 0.2 : moved } }
        func sample(_ value: Float) throws -> any MTLTexture { try device.texture(.rgba32, 2, 1) { _, _ in SIMD4<Float>(value, value, value, 1) } }
        let (target, stream) = (try device.output(.rgba32, 2, 1), Pass.Plan.Stream())
        var history = reconstruction_frame_history.still
        history.accumulation.certainty = .infinity
        history.rounds = 0
        let view = try reconstruction_frame_motion(camera, covering: target)
        let passes = try zip(colors, [depths[0], depths[0], depths[1]]).map { color, depth in
            Pass.plan(history.plan(seeing: view, reading: [.light: try sample(color), .depth: depth], writing: [.picture: target], following: stream))
        }
        _ = try await Renderer.shared(for: device).run(passes)
        let drawn = try target.raster(.rgba32)
        #expect(abs(drawn[0, 0].x - 1.75 / 3) < 1e-5)
        #expect(drawn[1, 0].x == 0.5)
    }
}
