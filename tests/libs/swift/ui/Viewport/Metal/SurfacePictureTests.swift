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
            _ = try await Renderer.shared(for: device).run([.plan(surface.shadowed(by: SurfaceShadow(toward: SIMD3(-1, 0, -0.2), record: record), into: target))])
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

    @Test(arguments: [(-1, 1), (1, 0)] as [(Double, Float)]) func aSplatFarFromTheOriginStandsInItsPlaceAndHidesBehindAWall(wall: Double, light: Float) async throws {
        let (device, side, site) = (try GPU.current.device, 64, SIMD3<Double>(4e6, 5e6, 0))
        let pose = try #require(CameraPose(eye: site + SIMD3(0, 0, 10), target: site, up: SIMD3(0, 1, 0), lens: .parallel(height: 8)))
        let camera = try #require(Camera(pose, aspect: 1, from: site, holding: [BoundingBox([site - 4, site + 4])]))
        let positions = try device.texture(.rgba32, side, side) { x, y in SIMD4((Float(x) + 0.5) / 8 - 4, 4 - (Float(y) + 0.5) / 8, Float(wall), 1) }
        let red = SplatCloud.Harmonic(SIMD3(1, -1, -1) * Float.pi.squareRoot())
        let splat = SplatCloud.Splat(center: SIMD3(1, 0, 0), opacity: 1, axes: simd_float3x3(diagonal: SIMD3(repeating: 0.3)))
        let cloud = try SplatCloud([splat], harmonics: [red], degree: .constant, from: site, on: device)
        let target = try device.output(.rgba32, side, side)
        _ = try await Renderer.shared(for: device).offscreen.submit { graph throws(RenderingError) in
            let passes = try SurfacePicture(points: .positions(positions), camera: camera).splatted(ModelCloud(cloud), into: target, graph: &graph)
            try graph.encode(passes)
        }.completion()
        let shown = try target.raster(.rgba32)
        #expect(abs(shown[40, 32].x - light) < 0.15)
        #expect(abs(shown[40, 32].y) < 0.02)
        #expect(shown[24, 32].w < 0.01)
    }

    @Test(arguments: [(4.8, true), (5.2, false)] as [(Double, Bool)]) func aSplatBesideTheEyeOfAWideLensHidesOnlyBehindTheWall(distance: Double, isShown: Bool) async throws {
        let (device, side) = (try GPU.current.device, 128)
        let pose = try #require(CameraPose(eye: .zero, target: SIMD3(0, 0, -1), up: SIMD3(0, 1, 0), lens: .fisheye(height: 1.3 * .pi)))
        let camera = try #require(Camera(pose, aspect: 1))
        let way = SIMD3<Double>(sin(.pi / 3), 0, -cos(.pi / 3))
        let positions = try device.texture(.rgba32, side, side) { _, _ in SIMD4(SIMD3<Float>(5 * way), 1) }
        let splat = SplatCloud.Splat(center: SIMD3<Float>(distance * way), opacity: 1, axes: simd_float3x3(diagonal: SIMD3(repeating: 0.3)))
        let cloud = try SplatCloud([splat], harmonics: [SplatCloud.Harmonic(.zero)], degree: .constant, on: device)
        let target = try device.output(.rgba32, side, side)
        _ = try await Renderer.shared(for: device).offscreen.submit { graph throws(RenderingError) in
            let passes = try SurfacePicture(points: .positions(positions), camera: camera).splatted(ModelCloud(cloud), into: target, graph: &graph)
            try graph.encode(passes)
        }.completion()
        let place = try #require(camera.place(of: distance * way))
        let cover = try target.raster(.rgba32)[Int(Double(side) * place.x), Int(Double(side) * place.y)].w
        #expect(isShown ? cover > 0.6 : cover < 0.05)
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
