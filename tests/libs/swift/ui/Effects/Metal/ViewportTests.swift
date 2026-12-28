internal import Fixtures
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import TestSupport
internal import Testing
internal import ViewportLayout
internal import simd

@testable internal import Effects

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.gpu) struct ViewportTests {
    @Test func aContactShadowFadesInOverTheDepthItsCallerStates() async throws {
        let device = try GPU.current.device
        let camera = try #require(ViewportCamera(clipFromWorld: matrix_identity_float4x4))
        let (width, height) = (16, 4)
        let positions = try device.texture(.rgba32, width, height) { x, y in SIMD4<Float>((Float(x) + 0.5) / 8 - 1, 1 - (Float(y) + 0.5) / 2, x < 8 ? 0.7 : 0.8, 1) }
        let normals = try device.texture(.rgba32, width, height) { _, _ in SIMD4<Float>(0, 0, -1, 0) }
        let surface = ViewportSurfaces(worldPosition: positions, worldNormal: normals)
        func shadow(fadingOver depths: SIMD2<Float>) async throws -> Float {
            let target = try device.output(.rgba32, width, height)
            let record = viewport_shadow.contact.with { shadow in
                shadow.sun = packed_float3(SIMD3(-1, 0, -0.2))
                shadow.reach = 0.5
                shadow.contact.thickness = 0.2
                shadow.contact.steps = 16
                shadow.contact.soft = depths
            }
            _ = try await Renderer.shared(for: device).run([record.pass(surface, camera: camera, into: target)])
            return try target.raster(.rgba32)[9, 2].x
        }
        let near = try await shadow(fadingOver: SIMD2(0.15, 0.6))
        let far = try await shadow(fadingOver: SIMD2(0.9, 1))
        #expect(near > far + 0.3)
    }

    @Test func anXrayOfNothingInViewLeavesThePictureAsItWas() async throws {
        let device = try GPU.current.device
        let camera = try #require(ViewportCamera(clipFromWorld: matrix_identity_float4x4))
        let beside = [SIMD3<Float>(2, 2, 0.5), SIMD3(3, 2, 0.5), SIMD3(2, 3, 0.5)].map { ViewportMeshVertex(position: $0, normal: SIMD3(0, 0, -1), color: .one) }
        let depth = try device.texture(MTLPixelFormat.depth32Float, 2, 2, usage: .renderTarget, storage: .private)
        let picture = SIMD4<Float>(0.5, 0.25, 0.125, 1)
        let target = try device.texture(.rgba32, 2, 2) { _, _ in picture }
        _ = try await Renderer.shared(for: device).run([ViewportGeometryBuffer(beside, device: device).xray(density: 1, behind: depth, camera: camera, into: target)])
        #expect(try target.raster(.rgba32)[0, 0] == picture)
    }

    @Test func aStillViewIsTheMeanOfItsSamplesAndAMovedSurfaceStartsAgain() async throws {
        let device = try GPU.current.device
        let colors: [Float] = [0.25, 1, 0.5]
        let camera = try #require(ViewportCamera(clipFromWorld: matrix_identity_float4x4))
        let depths = try [Float(0.2), 0.9].map { moved in try device.texture(.r32, 2, 1) { x, _ in x == 0 ? 0.2 : moved } }
        func sample(_ value: Float) throws -> any MTLTexture { try device.texture(.rgba32, 2, 1) { _, _ in SIMD4<Float>(value, value, value, 1) } }
        let views = try colors.map { _ in try AccumulatedView(color: device.output(.rgba32, 2, 1), state: device.output(.rgba32, 2, 1), surface: device.output(Texels<SIMD2<UInt32>>(.rg32Uint), 2, 1))
        }
        let passes = try [
            views[0].accumulating(sample(colors[0]), depth: depths[0], camera: camera), views[1].accumulating(sample(colors[1]), depth: depths[0], camera: camera, onto: views[0]),
            views[2].accumulating(sample(colors[2]), depth: depths[1], camera: camera, onto: views[1])
        ]
        _ = try await Renderer.shared(for: device).run(passes)
        let target = views[2].color
        let drawn = try target.raster(.rgba32)
        #expect(abs(drawn[0, 0].x - 1.75 / 3) < 1e-5)
        #expect(drawn[1, 0].x == 0.5)
    }
}
