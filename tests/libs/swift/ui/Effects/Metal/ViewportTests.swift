internal import EffectsLayout
internal import Fixtures
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import TestSupport
internal import Testing
internal import simd

@testable internal import Effects

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.gpu) struct ViewportTests {
    @Test func aContactShadowFadesInOverTheDepthItsCallerStates() async throws {
        let device = try GPU.current.device
        let camera = try #require(ViewportCamera(clipFromWorld: matrix_identity_float4x4))
        let (width, height) = (16, 4)
        let positions = try device.texture(.rgba32, width, height) { x, y in
            SIMD4<Float>((Float(x) + 0.5) / 8 - 1, 1 - (Float(y) + 0.5) / 2, x < 8 ? 0.7 : 0.8, 1)
        }
        let normals = try device.texture(.rgba32, width, height) { _, _ in SIMD4<Float>(0, 0, -1, 0) }
        let surface = ViewportSurfaces(worldPosition: positions, worldNormal: normals)
        func shadow(fadingOver depths: SIMD2<Float>) async throws -> Float {
            let target = try device.output(.rgba32, width, height)
            let record = ContactShadow.standard.with { shadow in
                shadow.light = SIMD3(-1, 0, -0.2)
                shadow.length = 0.5
                shadow.thickness = 0.2
                shadow.steps = 16
                shadow.depthFade = depths
            }
            _ = try await Renderer.shared(for: device).run([record.pass(surface, camera: camera, into: target)])
            return try target.raster(.rgba32)[9, 2].x
        }
        let near = try await shadow(fadingOver: SIMD2(0.15, 0.6))
        let far = try await shadow(fadingOver: SIMD2(0.9, 1))
        #expect(near > far + 0.3)
    }

    @Test func aStillViewIsTheMeanOfItsSamplesAndAMovedSurfaceStartsAgain() async throws {
        let device = try GPU.current.device
        let colors: [Float] = [0.25, 1, 0.5]
        let places = try [Float(0), 5].map { moved in try device.texture(.rgba32, 2, 1) { x, _ in SIMD4<Float>(Float(x) * moved, 0, 0, 1) } }
        func sample(_ value: Float) throws -> any MTLTexture { try device.texture(.rgba32, 2, 1) { _, _ in SIMD4<Float>(value, value, value, 1) } }
        let first = AccumulatedView(color: try sample(colors[0]), positions: places[0])
        let held = try device.output(.rgba32, 2, 1)
        let target = try device.output(.rgba32, 2, 1)
        let second = try first.adding(color: sample(colors[1]), positions: places[0], disocclusionDistance: 0.1, into: held)
        let third = try second.next.adding(color: sample(colors[2]), positions: places[1], disocclusionDistance: 0.1, into: target)
        _ = try await Renderer.shared(for: device).run([second.pass, third.pass])
        let drawn = try target.raster(.rgba32)
        #expect(abs(drawn[0, 0].x - 1.75 / 3) < 1e-5)
        #expect(drawn[1, 0].x == 0.5)
    }
}
