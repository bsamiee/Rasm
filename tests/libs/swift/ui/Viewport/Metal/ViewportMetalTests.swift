internal import CustomDump
internal import Effects
internal import EffectsLayout
internal import Fixtures
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import ShadingLayout
internal import TestSupport
internal import Testing
internal import Vector
internal import VectorLayout
internal import ViewportLayout
internal import simd

@testable internal import Viewport

// --- [FIXTURES] ------------------------------------------------------------------------

private func frontCamera() throws -> ViewportCamera {
    let pose = try #require(CameraPose(eye: SIMD3(0, 0, 5), target: .zero, up: SIMD3(0, 1, 0), lens: .parallel(height: 10)))
    return ViewportCamera(try #require(Camera(pose, aspect: 1)))
}

private func seenFromAbove() throws -> ViewportCamera {
    let pose = try #require(CameraPose(eye: SIMD3(0, 0, 5), target: .zero, up: SIMD3(0, 1, 0)))
    return ViewportCamera(try #require(Camera(pose, aspect: 1)))
}

private func sheet(at height: Float, side: Int = 16, covering isCovered: (_ x: Int) -> Bool = { _ in true }) throws -> any MTLTexture {
    let pitch = 10 / Float(side)
    return try GPU.current.device.texture(.rgba32, side, side) { x, y in
        let (across, up) = ((Float(x) + 0.5) * pitch - 5, 5 - (Float(y) + 0.5) * pitch)
        return isCovered(x) ? SIMD4<Float>(across, up, height, 1) : .zero
    }
}

extension ViewportSurfaces {
    fileprivate func values(of reading: Reading) async throws -> [Float] {
        let device = try GPU.current.device
        let values = try device.texture(.rg32Float, points.texture.width, points.texture.height)
        _ = try await Renderer.shared(for: device).run([.plan(measured(reading, into: values))])
        return try values.texels(SIMD2<Float>.self).map(\.x)
    }
}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.gpu) struct ViewportMetalTests {

    // --- [CAMERAS]

    @Test func aTileKeepsTheRaysOfItsPlaceInTheWholePicture() throws {
        let pose = try #require(CameraPose(eye: SIMD3(0, 0, 5), target: .zero, up: SIMD3(0, 1, 0)))
        let camera = ViewportCamera(try #require(Camera(pose, aspect: 4.0 / 3)), tile: (SIMD2(200, 150), SIMD2(800, 600)))
        let (local, whole) = try camera.views(over: SIMD2(200, 150))
        let (part, full) = (shading_camera_plane(local.camera.lens, SIMD2(35.5, 18.5)), shading_camera_plane(whole.camera.lens, SIMD2(235.5, 168.5)))
        #expect(simd_distance(part, full) < 1e-6)
    }

    // --- [GEOMETRY]

    @Test(arguments: [([.zero, SIMD3(1, 0, 0)], [0, 1, 2]), ([.zero, SIMD3(1, 0, 0), SIMD3(0, 1, 0)], [0, 1]), ([.zero, SIMD3(1, 0, 0), SIMD3(0, .nan, 0)], [0, 1, 2])] as [([SIMD3<Float>], [UInt32])])
    func aMeshRefusesCornersItDoesNotHold(positions: [SIMD3<Float>], triangles: [UInt32]) throws {
        let device = try GPU.current.device
        #expect(throws: RenderingError.unmet(.parameters)) { try ViewportMesh(positions: positions, triangles: triangles, on: device) }
    }

    @Test(arguments: [(.max - 1, 0, true), (.max, 0, false), (0, 0x0FFF_FFFE, true), (0, 0x0FFF_FFFF, false)] as [(UInt32, UInt32, Bool)]) func aMeshRefusesNumbersThatItsPartsAndSlotsCarryTooFar(
        object: UInt32, material: UInt32, isHeld: Bool
    ) throws {
        var mesh = try ViewportMesh(positions: [.zero, SIMD3(1, 0, 0), SIMD3(0, 1, 0)], triangles: [0, 1, 2], slots: [1], parts: [1], on: GPU.current.device)
        (mesh.object, mesh.material) = (object, material)
        #expect((try? mesh.body.object) == (isHeld ? object : nil))
    }

    @Test func aMeshFarFromTheOriginKeepsAMeterOfItsMove() throws {
        var mesh = try ViewportMesh(positions: [.zero, SIMD3(1, 0, 0), SIMD3(0, 1, 0)], triangles: [0, 1, 2], from: SIMD3(0x1p24 + 1, 0, 0), on: GPU.current.device)
        mesh.translation.x = -0x1p24
        #expect(try mesh.placed(from: .zero).origin.x == 1)
    }

    @Test(
        arguments: [(3, 4, .success(16)), (3, 2, .failure(.unmet(.parameters))), (3, .max, .failure(.unmet(.parameters))), (0, 4, .failure(.unmet(.parameters)))]
            as [(Float, Int, Result<Int, RenderingError>)]) func aStraightTubeHasOneRingOfFacesAndACapAtEachEnd(length: Float, sides: Int, expected: Result<Int, RenderingError>) throws
    {
        let device = try GPU.current.device
        let radius: Float = length > 0 ? 0.5 : 0
        let places = [0, 1, 2, 3].map { step in SIMD4<Float>(0, 0, length * Float(step) / 3, radius) }
        let tube = CubicTube(start: places[0], startHandle: places[1], endHandle: places[2], end: places[3])
        #expect(Result { () throws(RenderingError) in try ViewportMesh(tubes: [tube], sides: sides, on: device).triangles } == expected)
    }

    @Test(arguments: [(52, 96, true), (51, 96, false), (52, 95, false)]) func aSplatNeedsItsWholeRowAndEveryHarmonicOfItsDegree(rows: Int, harmonics: Int, fits: Bool) throws {
        let device = try GPU.current.device
        let buffers = try [rows, harmonics].map { length in try #require(device.makeBuffer(length: length, options: .storageModeShared)) }
        let made = Result { () throws(RenderingError) in try ViewportSplats(rows: buffers[0], harmonics: buffers[1], count: 1, degree: 3).count }
        #expect(made == (fits ? .success(1) : .failure(.unmet(.parameters))))
    }

    @Test(arguments: [(SIMD3(0, 0, 0), 1, true), (SIMD3(0, .infinity, 0), 1, false), (SIMD3(0, 0, 0), 70_000, false)] as [(SIMD3<Float>, Float, Bool)])
    func aCloudRefusesPlacesAndColorsItsRowsCannotHold(center: SIMD3<Float>, coefficient: Float, fits: Bool) throws {
        let device = try GPU.current.device
        let splat = effect_splat(center: center, opacity: 1, axes: matrix_identity_float3x3)
        let made = Result { () throws(RenderingError) in try ViewportSplats([splat], harmonics: [SIMD3(repeating: coefficient)], degree: 0, on: device).count }
        #expect(made == (fits ? .success(1) : .failure(.unmet(.parameters))))
    }

    // --- [DRAWING]

    @Test func depthsOfAnotherSizeThanTheirPositionsAreRefused() throws {
        let device = try GPU.current.device
        let positions = try device.texture(.rgba32, 16, 16) { _, _ in SIMD4<Float>.one }
        let depths = try device.texture(.r32, 8, 16) { _, _ in Float(0.5) }
        let surfaces = try ViewportSurfaces(points: .positions(positions, depths: depths), camera: frontCamera())
        #expect(throws: RenderingError.unmet(.matchingExtent)) { try surfaces.toned(.lit, into: device.output(.rgba16, 16, 16)) }
    }

    @Test func depthsAreDrawnOnlyWhereNoneAreGiven() throws {
        let (positions, depths) = (try sheet(at: 0), try GPU.current.device.texture(.r32, 16, 16) { _, _ in Float(0.5) })
        let given: [ViewportSurfaces.Points] = [.positions(positions), .positions(positions, depths: depths), .depths(depths)]
        let calls = try given.map { points in
            let seen = Recorded<Bool>()
            _ = try ViewportSurfaces(points: points, camera: seenFromAbove()).withDepths { _, held in
                _ = seen.append(held === depths)
                Pass.copy(from: held, to: positions)
            }
            return seen.elements
        }
        expectNoDifference(calls, [[], [true], [true]])
    }

    @Test func aDraftedLineIsInkAcrossTheMiddleAlone() async throws {
        let device = try GPU.current.device
        let picture = try device.output(.rgba16, 64, 64)
        let lines = try ViewportLines([[SIMD3(-4, 0, 0), SIMD3(4, 0, 0)]], on: device)
        let ink = ViewportLines.Rule(visible: ViewportLines.Pen(width: 3, color: .one))
        _ = try await Renderer.shared(for: device).run([lines.drafted(by: [ink], from: frontCamera(), into: picture, load: .clear)])
        let drawn = try picture.raster(.rgba16)
        #expect(drawn[32, 32].min() > 0.9)
        expectNoDifference([drawn[2, 2], drawn[32, 2], drawn[61, 61]], [.zero, .zero, .zero])
    }

    @Test func aLineBehindASurfaceTakesItsHiddenPen() async throws {
        let device = try GPU.current.device
        let (camera, picture) = (try frontCamera(), try device.output(.rgba16, 64, 64))
        let surface = ViewportSurfaces(points: .positions(try sheet(at: 2, side: 64) { x in x < 32 }), camera: camera)
        let lines = try ViewportLines([[SIMD3(-4, 0, 0), SIMD3(4, 0, 0)]], on: device)
        let pens = ViewportLines.Rule(visible: ViewportLines.Pen(width: 3, color: .one), hidden: ViewportLines.Pen(width: 3, color: SIMD4(1, 0, 0, 1)))
        _ = try await Renderer.shared(for: device).run([lines.drafted(by: [pens], behind: surface, from: camera, into: picture, load: .clear)])
        let drawn = try picture.raster(.rgba16)
        #expect(drawn[14, 32].x > 0.9 && drawn[14, 32].y < 0.1)
        #expect(drawn[50, 32].min() > 0.9)
    }

    @Test func aSurfaceTakesAsManyMarksAsItsTableHolds() async throws {
        let device = try GPU.current.device
        let surfaces = try ViewportSurfaces(points: .depths(device.texture(.r32, 16, 16) { _, _ in Float(0.5) }), camera: frontCamera())
        let target = try device.output(.rgba16, 16, 16)
        func mark(_ count: Int) async throws {
            _ = try await Renderer.shared(for: device).run([.plan(surfaces.marked(Array(repeating: viewport_mark(.lines, ink: .one), count: count), into: target))])
        }
        try await mark(64)
        await #expect(throws: RenderingError.self) { try await mark(65) }
    }

    @Test func aPhotographIsTonedOnNormalsFittedIntoTheHolesOfAScan() async throws {
        let device = try GPU.current.device
        let positions = try device.texture(.rgba32, 16, 16) { x, y in SIMD4<Float>(Float(x) - 7.5, 7.5 - Float(y), 0, 1) }
        let photograph = try device.texture(.rgba16, 16, 16) { _, _ in SIMD4<Float16>(0.5, 0.25, 0, 1) }
        let white = try device.texture(.rgba16, 4, 4) { _, _ in SIMD4<Float16>.one }
        let measured = try device.texture(.rgba16, 16, 16) { x, y in x == 8 && y == 8 ? .zero : SIMD4<Float16>(0, 0, 1, 0) }
        let (fitted, toned) = (try device.output(.rgba16, 16, 16), try device.output(.rgba16, 16, 16))
        let scan = try ViewportSurfaces(points: .positions(positions), normals: measured, color: photograph, camera: frontCamera())
        let filled = ViewportSurfaces(points: scan.points, normals: fitted, color: photograph, camera: scan.camera)
        _ = try await Renderer.shared(for: device).run([.plan(scan.fittedNormals(into: fitted)), .plan(filled.toned(.captured, by: white, into: toned))])
        let (normal, color) = (try fitted.raster(.rgba16)[8, 8], try toned.raster(.rgba16)[8, 8])
        #expect(normal.snapped(to: SIMD4(0, 0, 1, normal.w), within: 0.05) == SIMD4(0, 0, 1, normal.w))
        #expect(color.snapped(to: SIMD4(0.5, 0.25, 0, 1), within: 0.05) == SIMD4(0.5, 0.25, 0, 1))
    }

    @Test func reflectionLinesWithoutANumberTakeTheirUsualCount() {
        expectNoDifference(ColorScale.reflectionLines(.nan, softness: .nan), ColorScale.reflectionLines())
        #expect(ColorScale.reflectionLines(1, softness: 0).stops.map(\.share).count == 10)
    }

    // --- [READINGS]

    @Test(arguments: [(3, true, nil, 2), (0, true, 4, nil), (3, false, 4, nil)] as [(Float, Bool, Float?, Float?)]) func aPartIsSeenUnlessSomethingStandsBeforeIt(
        height: Float, isCovered: Bool, seen: Float?, hidden: Float?
    ) async throws {
        let surfaces = ViewportSurfaces(points: .positions(try sheet(at: 1)), camera: try seenFromAbove())
        let scene = ViewportSurfaces.Points.positions(try sheet(at: height) { _ in isCovered })
        func read(_ reading: viewport_reading) async throws -> Float? {
            var measure = viewport_measure.standard
            (measure.reading, measure.tolerance) = (reading, 0.5)
            let value = try await surfaces.values(of: ViewportSurfaces.Reading(measure, scene: scene))[8 * 16 + 8]
            return value.isFinite ? value.rounded() : nil
        }
        let found = [try await read(.seen), try await read(.hidden)]
        expectNoDifference(found, [seen, hidden])
    }

    @Test func aHeadingTurnsFromNorthAndIsMissingOnLevelGround() async throws {
        let normals = try GPU.current.device.texture(.rgba16, 16, 16) { x, y in y < 8 ? SIMD4<Float16>(0, 0, 1, 0) : SIMD4<Float16>(x < 8 ? 1 : -1, 0, 0, 0) }
        let surfaces = ViewportSurfaces(points: .positions(try sheet(at: 0)), normals: normals, camera: try seenFromAbove())
        var measure = viewport_measure.standard
        measure.reading = .heading
        let turns = try await surfaces.values(of: ViewportSurfaces.Reading(measure))
        #expect(abs(turns[12 * 16 + 2] - 1.5 * .pi) < 1e-3)
        #expect(abs(turns[12 * 16 + 13] - 0.5 * .pi) < 1e-3)
        #expect(turns[2 * 16 + 2].isNaN)
    }

    // --- [DAYLIGHT]

    @Test(arguments: [(1, 0), (2, 9)] as [(UInt32, Float)]) func sunsAddUpOverPassesUnlessSomethingOfTheirMaskStandsBeforeThem(mask: UInt32, arrived: Float) async throws {
        let device = try GPU.current.device
        let renderer = try Renderer.shared(for: device)
        let (corners, shape) = try device.triangles([SIMD3(-50, -50, 2), SIMD3(50, -50, 2), SIMD3(0, 90, 2)])
        let built = try await renderer.buildAccelerationStructure(shape, reading: [corners])
        let places = MTLPackedFloat4x3(columns: (MTLPackedFloat3Make(1, 0, 0), MTLPackedFloat3Make(0, 1, 0), MTLPackedFloat3Make(0, 0, 1), MTLPackedFloat3Make(0, 0, 0)))
        let instance = MTLIndirectAccelerationStructureInstanceDescriptor(
            transformationMatrix: places, options: .opaque, mask: 1, intersectionFunctionTableOffset: 0, userID: 0, accelerationStructureID: built.gpuResourceID)
        let instances = try device.buffer(withUnsafeBytes(of: instance) { bytes in unsafe Array(bytes) })
        let descriptor = MTL4InstanceAccelerationStructureDescriptor()
        descriptor.instanceDescriptorBuffer = MTL4BufferRange(bufferAddress: instances.gpuAddress, length: UInt64(instances.length))
        descriptor.instanceCount = 1
        let scene = ViewportAcceleration(try await renderer.buildAccelerationStructure(descriptor, reading: [instances, built]), dependencies: [built, corners, instances])
        let normals = try device.texture(.rgba16, 16, 16) { _, _ in SIMD4<Float16>(0, 0, 1, 0) }
        let surfaces = ViewportSurfaces(points: .positions(try sheet(at: 0)), normals: normals, camera: try seenFromAbove())
        var exposure = viewport_exposure.standard
        exposure.mask = mask
        let suns = Array(repeating: (toward: SIMD3<Float>(0, 0, 1), light: Float(1)), count: 9)
        let (first, second, values) = (try device.texture(.rg32Float, 16, 16), try device.texture(.rg32Float, 16, 16), try device.output(.rgba16, 16, 16))
        _ = try await renderer.run([
            surfaces.sunlight(from: suns, as: exposure, through: scene, total: first, into: values),
            surfaces.sunlight(from: suns, as: exposure, through: scene, adding: first, total: second, into: values)
        ])
        let sums = [try first.texels(SIMD2<Float>.self)[8 * 16 + 8], try second.texels(SIMD2<Float>.self)[8 * 16 + 8]]
        expectNoDifference(sums, [SIMD2(arrived, 9), SIMD2(2 * arrived, 18)])
    }

    // --- [TERRAIN]

    @Test func terrainStandsOnItsPlaneAtTheMiddleOfEachCell() async throws {
        let device = try GPU.current.device
        let plane = try #require(ViewportPlane(origin: SIMD3(10, 20, 30), normal: SIMD3(0, -1, 0), across: SIMD3(1, 0, 0)))
        let ground = TerrainLines(heights: try device.texture(.r32, 2, 2) { _, _ in Float(4) }, cell: SIMD2(2, 3), rise: 0.5, plane: plane)
        let places = try device.output(.rgba32, 2, 2)
        _ = try await FrameRing(device: device, depth: .double).submit { graph throws(RenderingError) in
            let surfaces = try ViewportSurfaces(over: ground, width: 2, height: 2, graph: &graph)
            try graph.encode(.copy(from: surfaces.points.texture, to: places))
        }.completion()
        #expect(simd_distance(try ground.overhead.origin, SIMD3(12, 20, 27)) < 1e-9)
        #expect(simd_distance(try places.raster(.rgba32)[0, 0], SIMD4(-1, -2, 1.5, 1)) < 1e-4)
    }

    @Test func waterLinesStandFartherApartWithEachLevelFromTheShore() async throws {
        let device = try GPU.current.device
        let heights = try device.texture(.r32, 32, 32) { x, _ in Float(x) - 20.25 }
        let terrain = TerrainLines(heights: heights, cell: .one, rise: 1)
        let contours = try await terrain.water(below: 0, first: 2, growth: 1, count: 3, on: Renderer.shared(for: device).offscreen)
        let places = Dictionary(grouping: contours, by: \.level).mapValues { lines in lines.flatMap(\.path.points).map(\.x) }
        #expect(Set(places.keys) == [1, 2, 3])
        let shore: Float = 20.75
        zip([1, 2, 3], [2, 5, 9] as [Float]).forEach { level, distance in #expect(places[level]?.filter { x in abs(shore - x - distance) > 1 } == [], "level \(level)") }
    }

    @Test(arguments: [0, Int(vector_level_limit) + 1]) func waterRefusesACountOfLevelsItCannotDraw(count: Int) async throws {
        let device = try GPU.current.device
        let terrain = TerrainLines(heights: try device.texture(.r32, 32, 32) { x, _ in Float(x) - 10 }, cell: .one)
        await #expect(throws: RenderingError.unmet(.parameters)) { try await terrain.water(below: 0, first: 2, growth: 1, count: count, on: Renderer.shared(for: device).offscreen) }
    }

    @Test func hachuresRefuseLevelsAndFallsThatGiveThemNoSlope() async throws {
        let device = try GPU.current.device
        let ring = try Renderer.shared(for: device).offscreen
        let terrain = TerrainLines(heights: try device.texture(.r32, 32, 32) { x, _ in Float(x) - 10 }, cell: .one)
        let pen = TerrainLines.Hachures(spacing: 2, stroke: VectorStroke(width: 1), color: .one, light: SIMD3(0, 0, 1))
        await #expect(throws: RenderingError.unmet(.parameters)) { try await terrain.hachures(pen, from: [1, 2], rings: 0, on: ring) }
        await #expect(throws: RenderingError.unmet(.parameters)) { try await terrain.hachures(pen, from: [1, 2], rings: 2, on: ring) }
        await #expect(throws: RenderingError.unmet(.parameters)) { try await terrain.hachures(pen, across: [], fall: 0, on: ring) }
    }
}
