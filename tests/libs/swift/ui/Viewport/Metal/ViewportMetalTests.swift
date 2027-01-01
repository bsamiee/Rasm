internal import CustomDump
internal import Effects
internal import EffectsLayout
internal import Fixtures
internal import Imaging
@unsafe @preconcurrency internal import Metal
internal import ReconstructionLayout
internal import ShadingLayout
internal import TestSupport
internal import Testing
internal import Vector
internal import VectorLayout
internal import ViewportLayout
internal import simd

@testable internal import Rendering
@testable internal import Viewport

// --- [FIXTURES] ------------------------------------------------------------------------

private let parallel = CameraLens.parallel(height: 10)
private let perspective = CameraLens.perspective(height: 0.6)

private func frontCamera(from origin: SIMD3<Double> = .zero, lens: CameraLens = parallel) throws -> ViewportCamera {
    let pose = try #require(CameraPose(eye: origin + SIMD3(0, 0, 5), target: origin, up: SIMD3(0, 1, 0), lens: lens))
    return ViewportCamera(try #require(Camera(pose, aspect: 1, from: origin)))
}

private func sheet(at height: Float, side: Int = 16, covering isCovered: (_ x: Int) -> Bool = { _ in true }) throws -> any MTLTexture {
    let span = Float(parallel.height)
    let pitch = span / Float(side)
    return try GPU.current.device.texture(.rgba32, side, side) { x, y in
        let (across, up) = ((Float(x) + 0.5) * pitch - span / 2, span / 2 - (Float(y) + 0.5) * pitch)
        return isCovered(x) ? SIMD4<Float>(across, up, height, 1) : .zero
    }
}

extension ViewportSurfaces {
    fileprivate static func ground(from camera: ViewportCamera) throws -> Self {
        let positions = try sheet(at: 0)
        let normals = try positions.device.texture(.rgba16, positions.width, positions.height) { _, _ in SIMD4<Float16>(0, 0, 1, 0) }
        return Self(points: .positions(positions), normals: normals, camera: camera)
    }

    fileprivate func output<Value>(_ texels: Texels<Value>) throws -> any MTLTexture {
        let source = points.texture
        return try source.device.output(texels, source.width, source.height)
    }

    fileprivate func values(of reading: Reading) async throws -> Raster<SIMD2<Float>> {
        let values = try output(.rg32)
        _ = try await Renderer.shared(for: values.device).run([.plan(measured(reading, into: values))])
        return try values.raster(.rg32)
    }
}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.gpu) struct ViewportMetalTests {
    private let renderer: Renderer
    private var device: any MTLDevice { renderer.device }

    init() throws { renderer = try Renderer.shared(for: GPU.current.device) }

    // --- [GEOMETRY]

    @Test(arguments: [([.zero, SIMD3(1, 0, 0)], [0, 1, 2]), ([.zero, SIMD3(1, 0, 0), SIMD3(0, 1, 0)], [0, 1]), ([.zero, SIMD3(1, 0, 0), SIMD3(0, .nan, 0)], [0, 1, 2])] as [([SIMD3<Float>], [UInt32])])
    func aMeshRefusesCornersItDoesNotHold(positions: [SIMD3<Float>], triangles: [UInt32]) throws {
        #expect(throws: RenderingError.unmet(.parameters)) { try ViewportMesh(positions: positions, triangles: triangles, on: device) }
    }

    @Test func aMeshIncludesItsLargestPartAndSlotInTheIdentityLimits() throws {
        var mesh = try ViewportMesh(positions: [.zero, SIMD3(1, 0, 0), SIMD3(0, 1, 0)], triangles: [0, 1, 2], slots: [1], parts: [1], on: device)
        let last = viewport_identity_unpacked(.init(repeating: .max)).material
        (mesh.object, mesh.material) = (.max - 1, last - 1)
        let body = try mesh.body
        #expect(body.object == .max - 1)
        #expect(body.material == last - 1)
        mesh.object = .max
        #expect(throws: RenderingError.unmet(.parameters)) { try mesh.body }
        (mesh.object, mesh.material) = (0, last)
        let error = #expect(throws: RenderingError.self) { try mesh.body }
        #expect(error?.refusal?.reason == .outside(0...Double(last)))
        #expect(error?.refusal?.value == Double(last) + 1)
    }

    @Test func aMeshFarFromTheOriginKeepsAMeterOfItsMove() throws {
        var mesh = try ViewportMesh(positions: [.zero, SIMD3(1, 0, 0), SIMD3(0, 1, 0)], triangles: [0, 1, 2], from: SIMD3(0x1p24 + 1, 0, 0), on: device)
        mesh.translation.x = -0x1p24
        #expect(try mesh.placed(from: .zero).origin.x == 1)
    }

    @Test func aStraightTubeSharesItsPolesAndPacksThreeFloatsPerVertex() throws {
        let tube = CubicTube(start: SIMD4(0, 0, 0, 0.5), startHandle: SIMD4(0, 0, 1, 0.5), endHandle: SIMD4(0, 0, 2, 0.5), end: SIMD4(0, 0, 3, 0.5))
        let mesh = try ViewportMesh(tubes: [tube], sides: 4, on: device)
        let body = try mesh.body
        try #require(mesh.vertices == 10)
        try #require(mesh.triangles == 16)
        let positions = try #require(mesh.buffers.first { buffer in buffer.gpuAddress == body.positions }).values(Float.self, count: mesh.vertices * 3)
        let vertices = stride(from: 0, to: positions.count, by: 3).map { index in SIMD3(positions[index], positions[index + 1], positions[index + 2]) }
        let corners = try #require(mesh.buffers.first { buffer in buffer.gpuAddress == body.triangles }).values(UInt32.self, count: mesh.triangles * 3)
        let parts = try #require(mesh.buffers.first { buffer in buffer.gpuAddress == body.parts }).values(UInt32.self, count: mesh.triangles)
        #expect(Set(parts) == [0])
        #expect(Set(vertices.map(\.z)) == [-0.5, 0, 3, 3.5])
        try #require(corners.allSatisfy { corner in corner < vertices.count })
        #expect(
            stride(from: 0, to: corners.count, by: 3).allSatisfy { index in
                let points = corners[index..<(index + 3)].map { corner in vertices[Int(corner)] }
                return simd_length_squared(simd_cross(points[1] - points[0], points[2] - points[0])) > 0
            })
        #expect(throws: RenderingError.unmet(.parameters)) { try ViewportMesh(tubes: [tube], sides: 2, on: device) }
        #expect(throws: RenderingError.unmet(.parameters)) { try ViewportMesh(tubes: [tube], sides: .max, on: device) }
        #expect(throws: RenderingError.unmet(.parameters)) { try ViewportMesh(tubes: [tube], within: 0, on: device) }
        var empty = tube
        empty.start.w = 0
        #expect(throws: RenderingError.unmet(.parameters)) { try ViewportMesh(tubes: [empty], on: device) }
    }

    @Test(arguments: [(52, 96, true), (51, 96, false), (52, 95, false)]) func aSplatNeedsItsWholeRowAndEveryHarmonicOfItsDegree(rows: Int, harmonics: Int, fits: Bool) throws {
        let buffers = try [rows, harmonics].map { length in try #require(device.makeBuffer(length: length, options: .storageModeShared)) }
        let made = Result { () throws(RenderingError) in try ViewportSplats(rows: buffers[0], harmonics: buffers[1], count: 1, degree: 3).count }
        #expect(made == (fits ? .success(1) : .failure(.unmet(.parameters))))
    }

    @Test(arguments: [(SIMD3(0, 0, 0), 1, true), (SIMD3(0, .infinity, 0), 1, false), (SIMD3(0, 0, 0), 70_000, false)] as [(SIMD3<Float>, Float, Bool)])
    func aCloudRefusesPlacesAndColorsItsRowsCannotHold(center: SIMD3<Float>, coefficient: Float, fits: Bool) throws {
        let splat = effect_splat(center: center, opacity: 1, axes: matrix_identity_float3x3)
        let made = Result { () throws(RenderingError) in try ViewportSplats([splat], harmonics: [SIMD3(repeating: coefficient)], degree: 0, on: device).count }
        #expect(made == (fits ? .success(1) : .failure(.unmet(.parameters))))
    }

    @Test func consecutiveHarmonicsOccupyThreeHalfValuesEach() throws {
        let splat = effect_splat(center: .zero, opacity: 1, axes: matrix_identity_float3x3)
        let colors: [SIMD3<Float>] = [SIMD3(1, 2, 3), SIMD3(4, 5, 6), SIMD3(7, 8, 9), SIMD3(10, 11, 12)]
        let cloud = try ViewportSplats([splat], harmonics: colors, degree: 1, on: device)
        let expected = colors.flatMap { color in color.indices.map { Float16(color[$0]) } }
        expectNoDifference(try cloud.harmonics.values(Float16.self, count: expected.count), expected)
    }

    // --- [DRAWING]

    @Test func depthsOfAnotherSizeThanTheirPositionsAreRefused() throws {
        let positions = try device.texture(.rgba32, 16, 16) { _, _ in SIMD4<Float>.one }
        let depths = try device.texture(.r32, 8, 16) { _, _ in Float(0.5) }
        let surfaces = try ViewportSurfaces(points: .positions(positions, depths: depths), camera: frontCamera())
        #expect(throws: RenderingError.unmet(.matchingExtent)) { try surfaces.toned(.lit, into: surfaces.output(.rgba16)) }
    }

    @Test(arguments: [(true, false), (true, true), (false, true)]) func aDepthReadTwiceIsDrawnOnceOnlyForPositionsAlone(hasPositions: Bool, hasDepths: Bool) async throws {
        let positions = try sheet(at: 0)
        let depths = try device.texture(.r32, 16, 16) { _, _ in Float(0.5) }
        let points: ViewportSurfaces.Points = hasPositions ? .positions(positions, depths: hasDepths ? depths : nil) : .depths(depths)
        let surface = try ViewportSurfaces(points: points, camera: frontCamera())
        let picture = try surface.output(.rgba16)
        let passes = try surface.withDepths { paired, first throws(RenderingError) in
            try paired.withDepths { _, second throws(RenderingError) in
                Pass.recorded("Read depth") { _ in
                    #expect(first === second)
                    #expect((first === depths) == hasDepths)
                }
                Pass.plan(try ViewportSurfaces(points: .depths(second), camera: paired.camera).toned(.lit, into: picture))
            }
        }
        let metrics = try await renderer.run(passes, measurePasses: true)
        #expect(metrics.passTimings.count { $0.label == "Viewport.Depth" } == (hasDepths ? 0 : 1))
        #expect(try picture.raster(.rgba16)[8, 8].w == 1)
    }

    @Test(arguments: [false, true]) func aDraftedLineChangesPenOnlyBehindTheSurface(occluded: Bool) async throws {
        let (camera, picture) = (try frontCamera(), try device.output(.rgba16, 64, 64))
        let surface = occluded ? ViewportSurfaces(points: .positions(try sheet(at: 2, side: 64) { x in x < 32 }), camera: camera) : nil
        let lines = try ViewportLines([[SIMD3(-4, 0, 0), SIMD3(4, 0, 0)]], on: device)
        let hidden = occluded ? ViewportLines.Pen(width: 3, color: SIMD4(1, 0, 0, 1)) : nil
        let pens = ViewportLines.Rule(visible: ViewportLines.Pen(width: 3, color: .one), hidden: hidden)
        _ = try await renderer.run([lines.drafted(by: [pens], behind: surface, from: camera, into: picture, load: .clear)])
        let drawn = try picture.raster(.rgba16)
        #expect(drawn[14, 32].x > 0.9)
        #expect(occluded ? drawn[14, 32].y < 0.1 : drawn[14, 32].min() > 0.9)
        #expect(drawn[occluded ? 50 : 32, 32].min() > 0.9)
        expectNoDifference([drawn[2, 2], drawn[32, 2], drawn[61, 61]], [.zero, .zero, .zero])
    }

    @Test func aSurfaceTakesAsManyMarksAsItsTableHolds() async throws {
        let surfaces = try ViewportSurfaces(points: .depths(device.texture(.r32, 16, 16) { _, _ in Float(0.5) }), camera: frontCamera())
        let target = try surfaces.output(.rgba16)
        func mark(_ count: Int) async throws { _ = try await renderer.run([.plan(surfaces.marked(Array(repeating: viewport_mark(.lines, ink: .one), count: count), into: target))]) }
        let limit = Int(viewport_most_marks)
        try await mark(limit)
        let error = await #expect(throws: RenderingError.self) { try await mark(limit + 1) }
        #expect(error?.refusal?.reason == .outside(1...Double(limit)))
        #expect(error?.refusal?.value == Double(limit + 1))
    }

    @Test func aPhotographIsTonedOnNormalsFittedIntoTheHolesOfAScan() async throws {
        let positions = try sheet(at: 0) { x in x > 0 }
        let photograph = try device.texture(.rgba16, 16, 16) { _, _ in SIMD4<Float16>(0.5, 0, 0, 0.5) }
        let tint = try device.texture(.rgba16, 16, 16) { _, _ in SIMD4<Float16>(1, 0.5, 1, 1) }
        let identities = try device.texture(.rg32UInt, 16, 16) { x, _ in SIMD2<UInt32>(x < 8 ? 1 : 2, 0) }
        let white = try device.texture(.rgba16, 4, 4) { _, _ in SIMD4<Float16>.one }
        let tilted = SIMD4<Float16>(0.6, 0, 0.8, 0)
        let measured = try device.texture(.rgba16, 16, 16) { x, y in x == 9 && y == 8 ? tilted : .zero }
        let scan = try ViewportSurfaces(points: .positions(positions), normals: measured, identities: identities, tint: tint, color: photograph, camera: frontCamera())
        let (fitted, toned) = try (scan.output(.rgba16), scan.output(.rgba16))
        var filled = scan
        filled.normals = fitted
        _ = try await renderer.run([.plan(scan.fittedNormals(into: fitted)), .plan(filled.toned(.captured, by: white, colors: [SIMD4(0, 1, 0, 1)], into: toned))])
        let expected = Raster<SIMD4<Float16>>(width: 16, height: 16) { x, y in
            switch (x, y) {
            case (0, _): .zero
            case (9, 8): tilted
            default: SIMD4(0, 0, 1, 0)
            }
        }
        try fitted.raster(.rgba16).expect(matches: expected, within: 0.05)
        let colors = Raster<SIMD4<Float16>>(width: 16, height: 16) { x, _ in x == 0 ? .zero : SIMD4(0.5, 0.25, 0, 1) }
        try toned.raster(.rgba16).expect(matches: colors, within: 0.002)
    }

    @Test(arguments: [(0.5, 0, true), (0.5, 1, false), (0.75, 0, false)] as [(Float, UInt32, Bool)]) func oneMatchingLightSampleSufficesOnlyAtTheSameDepthAndCut(
        depth: Float, cut: UInt32, isLit: Bool
    ) async throws {
        let camera = try frontCamera()
        let current = try device.texture(.r32, 16, 16) { _, _ in Float(0.5) }
        let earlier = try device.texture(.r32, 8, 8) { _, _ in depth }
        let names = try device.texture(.rg32UInt, 16, 16) { _, _ in SIMD2<UInt32>(5, 3) }
        let sources = try device.texture(.rg32UInt, 8, 8) { x, y in viewport_identity_packed(.init(object: x == 4 && y == 4 ? 5 : 6, material: 3, cut: cut)) }
        let surface = ViewportSurfaces(points: .depths(current), identities: names, camera: camera)
        let previous = ViewportSurfaces(points: .depths(earlier), identities: sources, camera: camera)
        let (red, blue) = (SIMD4<Float16>(1, 0, 0, 1), SIMD4<Float16>(0, 0, 1, 1))
        let light = try device.texture(.rgba16, 8, 8) { _, _ in red }
        let scene = try device.texture(.rgba16, 16, 16) { _, _ in blue }
        let picture = try surface.output(.rgba16)
        var lighting = viewport_lighting()
        (lighting.gain, lighting.tolerance) = (1, 0.01)
        _ = try await renderer.run(surface.lit(by: light, from: previous, as: lighting, over: scene, into: picture))
        let shown = try picture.raster(.rgba16)
        #expect(shown[8, 8] == (isLit ? red : blue))
        #expect(shown[2, 2] == blue)
    }

    @Test func bouncedLightUsesThePackedObjectNumbersOfItsSurface() async throws {
        let light = try device.texture(.rgba16, 16, 16) { _, _ in SIMD4<Float16>.one }
        let depths = try device.texture(.r32, 16, 16) { _, _ in Float(0.5) }
        let packed = try device.texture(.rg32UInt, 16, 16) { x, _ in SIMD2(UInt32(x / 8), UInt32(7)) }
        let picture = try device.output(.rgba16, 16, 16)
        let camera = try frontCamera()
        let objects = [UInt32(1), 0].map { number in reconstruction_object_motion(number..<(number + 1), previousFromCurrent: matrix_identity_float4x4, reactivity: Float(number)) }
        func draw(_ identities: (any MTLTexture)?, moved: [reconstruction_object_motion]) async throws {
            let surface = ViewportSurfaces(points: .depths(depths), identities: identities, camera: camera)
            _ = try await renderer.run(surface.bounced(light, over: .still, moved: moved, into: picture, following: Pass.Plan.Stream()))
        }
        await #expect(throws: RenderingError.unmet(.requiredInput)) { try await draw(nil, moved: objects) }
        await #expect(throws: RenderingError.unmet(.parameters)) { try await draw(packed, moved: objects + objects) }
        try await draw(packed, moved: objects)
    }

    // --- [READINGS]

    @Test(arguments: [(3, true, nil, 2), (0, true, 4, nil), (3, false, 4, nil)] as [(Float, Bool, Float?, Float?)]) func aPartIsSeenUnlessSomethingStandsBeforeIt(
        height: Float, isCovered: Bool, seen: Float?, hidden: Float?
    ) async throws {
        let surfaces = ViewportSurfaces(points: .positions(try sheet(at: 1)), camera: try frontCamera(lens: perspective))
        let scene = ViewportSurfaces.Points.positions(try sheet(at: height) { _ in isCovered })
        func read(_ reading: viewport_reading) async throws -> Float? {
            var measure = viewport_measure.standard
            (measure.reading, measure.tolerance) = (reading, 0.5)
            let value = try await surfaces.values(of: .init(measure, scene: scene))[8, 8].x
            return value.isFinite ? value.rounded() : nil
        }
        let found = [try await read(.seen), try await read(.hidden)]
        expectNoDifference(found, [seen, hidden])
    }

    @Test func aHeadingTurnsFromNorthAndIsMissingOnLevelGround() async throws {
        let normals = try device.texture(.rgba16, 16, 16) { x, y in y < 8 ? SIMD4<Float16>(0, 0, 1, 0) : SIMD4<Float16>(x < 8 ? 1 : -1, 0, 0, 0) }
        let surfaces = ViewportSurfaces(points: .positions(try sheet(at: 0)), normals: normals, camera: try frontCamera(lens: perspective))
        var measure = viewport_measure.standard
        measure.reading = .heading
        let turns = try await surfaces.values(of: .init(measure))
        #expect(abs(turns[2, 12].x - 1.5 * .pi) < 1e-3)
        #expect(abs(turns[13, 12].x - 0.5 * .pi) < 1e-3)
        #expect(turns[2, 2].x.isNaN)
    }

    // --- [SUBMISSION]

    @Test(.gpu("ray tracing", isMet: { device in device.supportsRaytracing })) func aSubmittedDrawingHoldsTheSourcesBehindItsAddressesUntilRetirement() async throws {
        let ring = try FrameRing(device: device, depth: .double)
        let camera = try frontCamera()
        let ground = try ViewportSurfaces.ground(from: camera)
        let lines = try device.output(.rgba16, 64, 64)
        let (light, total, shadows) = try (ground.output(.rg32), ground.output(.rg32), ground.output(.rgba16))
        var measure = viewport_measure.standard
        measure.reading = .light
        measure.axis = .init(SIMD3<Float>.zero)
        let sun = shading_light.distant(toward: SIMD3(0, 0, 1), irradiance: .one)
        let plain = try await ground.values(of: .init(measure, lamps: [SceneLamp(sun)]))[8, 8].x
        try #require(plain > 0)

        weak var mesh: (any MTLBuffer)?
        weak var topology: (any MTLBuffer)?
        weak var lamp: (any MTLTexture)?
        weak var scene: (any MTLAccelerationStructure)?
        weak var primitive: (any MTLAccelerationStructure)?
        weak var instances: (any MTLBuffer)?

        func expectOwners(_ held: Bool, sourceLocation: SourceLocation = #Testing::sourceLocation) {
            #expect((mesh != nil) == held, sourceLocation: sourceLocation)
            #expect((topology != nil) == held, sourceLocation: sourceLocation)
            #expect((lamp != nil) == held, sourceLocation: sourceLocation)
            #expect((scene != nil) == held, sourceLocation: sourceLocation)
            #expect((primitive != nil) == held, sourceLocation: sourceLocation)
            #expect((instances != nil) == held, sourceLocation: sourceLocation)
        }

        func draw(ending: Result<Void, RenderingError> = .success(())) async throws -> GPUSubmission {
            let stroke = try ViewportLines([[SIMD3(-4, 0, 0), SIMD3(4, 0, 0)]], on: device)
            let pen = ViewportLines.Rule(visible: .init(width: 3, color: .one))
            let picture = try device.texture(.rgba16, 2, 2) { _, _ in SIMD4<Float16>.one }
            let reading = ViewportSurfaces.Reading(measure, lamps: [SceneLamp(sun, picture: .texture(picture))])
            let triangle = try ViewportMesh(positions: [SIMD3(-1, -1, 2), SIMD3(1, -1, 2), SIMD3(0, 1, 2)], triangles: [0, 1, 2], on: device)
            return try await ring.submit { graph throws(RenderingError) in
                try graph.encode(stroke.drafted(by: [pen], from: camera, into: lines, load: .clear))
                let buffers = graph.residency.retentions.resources.compactMap { resource in resource as? any MTLBuffer }
                topology = buffers.first { buffer in buffer.storageMode == .shared && buffer.length == MemoryLayout<viewport_edge>.stride }
                try graph.encode(.plan(ground.measured(reading, into: light)))
                let built = try ViewportAcceleration(of: [triangle], from: camera, graph: &graph)
                try graph.encode(ground.exposure(from: [(SIMD3(0, 0, 1), 1)], through: built, total: total, into: shadows))
                mesh = triangle.buffers.first
                lamp = picture
                scene = built.structure
                primitive = built.dependencies.first { $0 is any MTLAccelerationStructure } as? any MTLAccelerationStructure
                instances = built.dependencies.compactMap { $0 as? any MTLBuffer }.first { buffer in buffer.length == MemoryLayout<MTLIndirectAccelerationStructureInstanceDescriptor>.stride }
                expectOwners(true)
                try ending.get()
            }
        }

        await #expect(throws: RenderingError.cancelled) { try await draw(ending: .failure(.cancelled)) }
        #expect(ring.inFlightCount == 0)
        expectOwners(false)
        func complete(whileHeld: (GPUSubmission) async -> Void) async throws {
            let ticket = try await ring.commandQueue.held {
                let submitted = try await draw()
                await whileHeld(submitted)
                #expect(ring.inFlightCount == 1)
                expectOwners(true)
                return submitted
            }
            _ = try await ticket.completion()
            try await ring.waitForRetirement()
            expectOwners(false)
            let drawn = try lines.raster(.rgba16)
            #expect(drawn[32, 32].min() > 0.9)
            #expect(drawn[2, 2] == .zero)
            let lit = try light.raster(.rg32)
            #expect(abs(lit[8, 8].x - plain) < 1e-3)
            let sunlight = try total.raster(.rg32)
            expectNoDifference([sunlight[8, 8], sunlight[2, 8]], [SIMD2(0, 1), .one])
        }

        try await complete { _ in }
        try await complete { submitted in
            let executor = ManualExecutor()
            let waiting = Task(executorPreference: executor) { try await submitted.completion() }
            executor.runUntilIdle()
            waiting.cancel()
            executor.release()
            await #expect(throws: RenderingError.cancelled) { try await waiting.value }
        }
    }

    // --- [DAYLIGHT]

    @Test(
        .gpu("ray tracing", isMet: { device in device.supportsRaytracing }),
        arguments: [(nil, 7, [0, 0, 0]), ([2, 1], 7, [0, 1, 0]), ([2, 1], 2, [0, 1, 1]), ([2, 1], 4, [1, 1, 0])] as [([UInt32]?, UInt32, [Float])])
    func sharedTrianglesCastShadowsAtEachShownPlacementWithTheirOriginalMasks(shown: [UInt32]?, mask: UInt32, received: [Float]) async throws {
        let camera = try frontCamera(from: SIMD3(0x1p32, 0, 0))
        let triangle = try ViewportMesh(positions: [.zero, SIMD3(-1, -1, 0), SIMD3(1, -1, 0), SIMD3(0, 1, 0)], triangles: [1, 2, 3], from: camera.origin, on: device)
        let meshes = [0.0, -3.125, 3.125].map { offset in
            var placed = triangle
            placed.translation = SIMD3(offset, 0, 2)
            return placed
        }
        let ground = try ViewportSurfaces.ground(from: camera)
        let (total, values) = try (ground.output(.rg32), ground.output(.rgba16))
        var exposure = viewport_exposure.standard
        exposure.mask = mask
        _ = try await renderer.offscreen.submit { graph throws(RenderingError) in
            let scene = try ViewportAcceleration(of: meshes, shown: shown, from: camera, mask: { index, _ in 1 << index }, graph: &graph)
            #expect(scene.dependencies.count { $0 is any MTLAccelerationStructure } == 1)
            try graph.encode(ground.exposure(from: [(SIMD3(0, 0, 1), 1)], as: exposure, through: scene, total: total, into: values))
        }.completion()
        let sunlight = try total.raster(.rg32)
        expectNoDifference([2, 7, 12].map { column in sunlight[column, 8] }, received.map { light in SIMD2(light, 1) })
    }

    @Test(.gpu("ray tracing", isMet: { device in device.supportsRaytracing }), arguments: [(1, 0), (2, 9)] as [(UInt32, Float)]) func sunsAddUpOverPassesUnlessSomethingOfTheirMaskStandsBeforeThem(
        mask: UInt32, arrived: Float
    ) async throws {
        let (corners, shape) = try device.triangles([SIMD3(-50, -50, 2), SIMD3(50, -50, 2), SIMD3(0, 90, 2)])
        let built = try await renderer.buildAccelerationStructure(shape, reading: [corners])
        let places = MTLPackedFloat4x3(columns: (MTLPackedFloat3Make(1, 0, 0), MTLPackedFloat3Make(0, 1, 0), MTLPackedFloat3Make(0, 0, 1), MTLPackedFloat3Make(0, 0, 0)))
        let instance = MTLIndirectAccelerationStructureInstanceDescriptor(
            transformationMatrix: places, options: .opaque, mask: 1, intersectionFunctionTableOffset: 0, userID: 0, accelerationStructureID: built.gpuResourceID)
        let instances = try device.buffer(copying: instance)
        let descriptor = MTL4InstanceAccelerationStructureDescriptor()
        descriptor.instanceDescriptorBuffer = MTL4BufferRange(bufferAddress: instances.gpuAddress, length: UInt64(instances.length))
        descriptor.instanceCount = 1
        let scene = ViewportAcceleration(try await renderer.buildAccelerationStructure(descriptor, reading: [instances, built]), dependencies: [built, corners, instances])
        let surfaces = try ViewportSurfaces.ground(from: frontCamera(lens: perspective))
        var exposure = viewport_exposure.standard
        exposure.mask = mask
        let suns = Array(repeating: (toward: SIMD3<Float>(0, 0, 1), light: Float(1)), count: 9)
        let (first, second, values) = try (surfaces.output(.rg32), surfaces.output(.rg32), surfaces.output(.rgba16))
        #expect(throws: RenderingError.unmet(.disjointStorage)) { try surfaces.exposure(from: suns, as: exposure, through: scene, adding: first, total: first, into: values) }
        #expect(throws: RenderingError.unmet(.pixelFormat(.rgba16Float))) { try surfaces.exposure(from: suns, as: exposure, through: scene, adding: values, total: first, into: values) }
        _ = try await renderer.run([
            surfaces.exposure(from: suns, as: exposure, through: scene, total: first, into: values),
            surfaces.exposure(from: suns, as: exposure, through: scene, adding: first, total: second, into: values)
        ])
        let sums = try [first, second].map { texture in try texture.raster(.rg32)[8, 8] }
        let daylight = SIMD2(arrived, Float(suns.count))
        expectNoDifference(sums, [daylight, 2 * daylight])
        let night = [(toward: SIMD3<Float>(0, 0, -1), light: Float(3))]
        _ = try await renderer.run([surfaces.exposure(from: night, as: exposure, through: scene, adding: second, total: first, into: values)])
        #expect(try first.raster(.rg32)[8, 8] == 2 * daylight)
    }

    // --- [TERRAIN]

    @Test func terrainStandsOnItsPlaneAtTheMiddleOfEachCell() async throws {
        let plane = try #require(ViewportPlane(origin: SIMD3(10, 20, 30), normal: SIMD3(0, -1, 0), across: SIMD3(1, 0, 0)))
        let ground = TerrainLines(heights: try device.texture(.r32, 2, 2) { _, _ in Float(4) }, cell: SIMD2(2, 3), rise: 0.5, plane: plane)
        let places = try device.output(.rgba32, 2, 2)
        _ = try await renderer.offscreen.submit { graph throws(RenderingError) in
            let surfaces = try ViewportSurfaces(over: ground, size: SIMD2(2, 2), graph: &graph)
            try graph.encode(.copy(from: surfaces.points.texture, to: places))
        }.completion()
        #expect(simd_distance(try ground.overhead.origin, SIMD3(12, 20, 27)) < 1e-9)
        #expect(simd_distance(try places.raster(.rgba32)[0, 0], SIMD4(-1, -2, 1.5, 1)) < 1e-4)
    }

    @Test func waterLinesStandFartherApartWithEachLevelFromTheShore() async throws {
        let heights = try device.texture(.r32, 32, 32) { x, _ in Float(x) - 20.25 }
        let terrain = TerrainLines(heights: heights, cell: .one, rise: 1)
        let contours = try await terrain.water(below: 0, first: 2, growth: 1, count: 3, on: renderer.offscreen)
        let places = Dictionary(grouping: contours, by: \.level).mapValues { lines in lines.flatMap(\.path.points).map(\.x) }
        #expect(Set(places.keys) == [1, 2, 3])
        [Float(18.75), 15.75, 11.75].enumerated().forEach { index, expected in
            let points = places[index + 1, default: []]
            #expect(!points.isEmpty)
            #expect(points.allSatisfy { x in abs(x - expected) <= 1 })
        }
    }

    @Test(arguments: [0, Int(vector_level_limit) + 1]) func waterRefusesACountOfLevelsItCannotDraw(count: Int) async throws {
        let terrain = TerrainLines(heights: try device.texture(.r32, 32, 32) { x, _ in Float(x) - 10 }, cell: .one)
        await #expect(throws: RenderingError.unmet(.parameters)) { try await terrain.water(below: 0, first: 2, growth: 1, count: count, on: renderer.offscreen) }
    }

    @Test func hachuresRefuseLevelsAndFallsThatGiveThemNoSlope() async throws {
        let ring = renderer.offscreen
        let terrain = TerrainLines(heights: try device.texture(.r32, 32, 32) { x, _ in Float(x) - 10 }, cell: .one)
        let pen = TerrainLines.Hachures(spacing: 2, stroke: VectorStroke(width: 1), color: .one, light: SIMD3(0, 0, 1))
        await #expect(throws: RenderingError.unmet(.parameters)) { try await terrain.hachures(pen, from: [1, 2], rings: 0, on: ring) }
        await #expect(throws: RenderingError.unmet(.parameters)) { try await terrain.hachures(pen, from: [1, 2], rings: 2, on: ring) }
        await #expect(throws: RenderingError.unmet(.parameters)) { try await terrain.hachures(pen, across: [], fall: 0, on: ring) }
    }
}
