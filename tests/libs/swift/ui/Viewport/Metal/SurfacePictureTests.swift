internal import Fixtures
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import TestSupport
internal import Testing
internal import ViewportLayout
internal import simd

@testable internal import Viewport

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.gpu) struct SurfacePictureTests {
    private static let camera = Camera(clipFromScene: matrix_identity_float4x4)

    @Test func aContactShadowFadesInOverTheDepthItsCallerStates() async throws {
        let device = try GPU.current.device
        let camera = try #require(Self.camera)
        let (width, height) = (16, 4)
        let positions = try device.texture(.rgba32, width, height) { x, y in SIMD4<Float>((Float(x) + 0.5) / 8 - 1, 1 - (Float(y) + 0.5) / 2, x < 8 ? 0.7 : 0.8, 1) }
        let normals = try device.texture(.rgba32, width, height) { _, _ in SIMD4<Float>(0, 0, -1, 0) }
        let surface = SurfacePicture(points: .positions(positions), normals: normals, camera: camera)
        func shadow(fadingOver depths: SIMD2<Float>) async throws -> Float {
            let target = try device.output(.rgba32, width, height)
            var record = viewport_shadow.contact
            (record.reach, record.contact.thickness, record.contact.steps, record.contact.soft) = (0.5, 0.2, 16, depths)
            _ = try await Renderer.shared(for: device).run([.plan(surface.shadowed(record, toward: SIMD3(-1, 0, -0.2), into: target))])
            return try target.raster(.rgba32)[9, 2].x
        }
        let near = try await shadow(fadingOver: SIMD2(0.15, 0.6))
        let far = try await shadow(fadingOver: SIMD2(0.9, 1))
        #expect(near > far + 0.3)
    }

    @Test func copiesOfAPictureShowItsOwnColorsInItsOwnShares() async throws {
        let device = try GPU.current.device
        let camera = try #require(Self.camera)
        let side = 256
        let positions = try device.texture(.rgba32, side, side) { x, y in SIMD4<Float>((Float(x) + 0.5) / 128 - 1, 1 - (Float(y) + 0.5) / 128, 0.5, 1) }
        let normals = try device.texture(.rgba32, side, side) { _, _ in SIMD4<Float>(0, 0, -1, 0) }
        let picture = try device.texture(.rgba32, 16, 16) { x, y in SIMD4<Float>(SIMD3(repeating: [1, 10].contains(y / 4 * 4 + x / 4) ? 1 : 0), 1) }
        let target = try device.output(.rgba32, side, side)
        let wall = try #require(ModelPlane(origin: .zero, normal: SIMD3(0, 0, -1)))
        _ = try await Renderer.shared(for: device).offscreen.submit { graph throws(RenderingError) in
            let surface = SurfacePicture(points: .positions(positions), normals: normals, camera: camera)
            let texture = SurfaceTexture(picture, map: .opaque, tile: 0.25, plane: wall)
            try surface.textured([texture], graph: &graph).encode(.plain, into: target, graph: &graph)
        }.completion()
        let shown = try target.raster(.rgba32)
        let values = (0..<side * side).map { at in shown[at % side, at / side].x }
        let between = values.count { value in 0.05...0.95 ~= value }
        #expect(Float(between) / Float(values.count) < 0.03)
        #expect(abs(values.reduce(0, +) / Float(values.count) - 0.125) < 0.06)
    }

    @Test(arguments: [(1, 1), (9, 2), (24, 9)]) func roundsSpendEachSunOfEachRepeatOnce(suns: Int, repeats: Int) throws {
        let path = (0..<suns).map { index in SurfaceExposure.Sun(toward: SIMD3(Double(index), 0, 1), light: 2) } + [.init(toward: SIMD3(0, 0, -1), light: 5)]
        let exposure = SurfaceExposure(.suns(path), repeats: repeats)
        let camera = try #require(Self.camera).view(width: 1, height: 1)
        let spent = try (0..<exposure.rounds).map { round in try exposure.round(round, from: camera) }
        #expect(spent.map { round in Int(round.record.suns) } == spent.map(\.suns.count))
        #expect(spent.flatMap(\.suns).count == suns * repeats)
        #expect(abs(spent.flatMap(\.suns).reduce(0) { sum, sun in sum + sun.light } - Float(2 * suns)) < 0.001)
        #expect(Set(spent.map(\.record.sequence)).count == repeats)
    }

    @Test(arguments: [(1, 1), (8, 1), (20, 3)]) func skyRoundsReadEachRayOnce(rays: Int, repeats: Int) throws {
        let exposure = SurfaceExposure(.sky(rays: rays), repeats: repeats)
        let camera = try #require(Self.camera).view(width: 1, height: 1)
        let read = try (0..<exposure.rounds).flatMap { round in
            let record = try exposure.round(round, from: camera).record
            return record.sequence..<(record.sequence + record.rays)
        }
        #expect(read == Array(0..<UInt32(rays * repeats)))
    }
}
