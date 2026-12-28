internal import Effects
internal import Imaging
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import TestSupport
internal import Testing
internal import simd

@testable internal import Viewport

// --- [FIXTURES] ------------------------------------------------------------------------

private struct Stage {
    static let height = 8.0
    static let pixels = 64

    let device: any MTLDevice

    init() throws { device = try GPU.current.device }

    func boxes(_ lows: [SIMD3<Float>], sides: Range<Int> = 0..<6, slots: [UInt32] = [], parts: [UInt32] = []) async throws -> SurfaceMesh {
        let faces: [[UInt32]] = [[0, 2, 3, 1], [4, 5, 7, 6], [0, 1, 5, 4], [2, 6, 7, 3], [0, 4, 6, 2], [1, 3, 7, 5]]
        let positions = lows.flatMap { low in (0..<8).map { corner in low + SIMD3(Float(corner & 1), Float(corner >> 1 & 1), Float(corner >> 2 & 1)) } }
        let triangles = lows.indices.flatMap { box in faces[sides].flatMap { face in [0, 1, 2, 0, 2, 3].map { corner in UInt32(8 * box) + face[corner] } } }
        func spread(_ column: [UInt32]) -> [UInt32] { column.flatMap { value in repeatElement(value, count: 2 * sides.count) } }
        return try await SurfaceMesh(positions: .single(positions), triangles: triangles, slots: spread(slots), parts: spread(parts), on: device)
    }

    func pose(around center: SIMD3<Double> = .zero) throws -> CameraPose {
        try #require(CameraPose(eye: center + SIMD3(0, 0, 10), target: center, up: SIMD3(0, 1, 0), lens: .parallel(height: Self.height)))
    }

    func hit(_ objects: [ModelObject], at x: Double, _ y: Double = 0.5, around center: SIMD3<Double> = .zero, section: ModelSection = ModelSection()) async throws -> ModelHit? {
        let model = try ModelRenderer(ModelScene(objects), on: device)
        return try await model.hit(at: SIMD2(0.5 + x / Self.height, 0.5 - y / Self.height), from: pose(around: center), width: Self.pixels, height: Self.pixels, section: section)
    }

    func picture(of objects: [ModelObject], as style: ModelStyle) async throws -> any MTLTexture {
        let (model, session, ring) = (try ModelRenderer(ModelScene(objects), on: device), ComputeEffectSession(device: device), try FrameRing(device: device, depth: .double))
        let (output, pose) = (try device.output(.rgba32, Self.pixels, Self.pixels), try pose())
        let ticket = try await ring.submit { graph throws(RenderingError) in
            let frame = EffectFrame(covering: output, context: EffectContext(time: 0, destination: .extendedLinearSRGB))
            try model.encode(style, from: pose, into: EffectTextures(destination: output, session: session), in: frame, graph: &graph)
        }
        _ = try await ticket.completion()
        return output
    }
}

extension simd_double4x4 {
    fileprivate static func moved(_ x: Double, _ y: Double, _ z: Double) -> Self { Self(columns: (SIMD4(1, 0, 0, 0), SIMD4(0, 1, 0, 0), SIMD4(0, 0, 1, 0), SIMD4(x, y, z, 1))) }
}

extension ModelPlane { fileprivate static func facing(_ normal: SIMD3<Double>, through origin: SIMD3<Double>) throws -> Self { try #require(Self(origin: origin, normal: normal)) } }

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.gpu) struct ModelRendererTests {
    @Test func aClickNamesTheObjectNearestTheEye() async throws {
        let stage = try Stage()
        let box = try await stage.boxes([.zero])
        let objects = [ModelObject(id: 7, mesh: box), ModelObject(id: 3, mesh: box, transform: .moved(0.5, 0, 2))]
        let near = try #require(try await stage.hit(objects, at: 0.75))
        let far = try #require(try await stage.hit(objects, at: 0.25))
        let missed = try await stage.hit(objects, at: -0.25)
        #expect([near.object, far.object] == [3, 7])
        #expect(simd_distance(near.position, SIMD3(0.75, 0.5, 3)) < 0.1)
        #expect(simd_distance(far.position, SIMD3(0.25, 0.5, 1)) < 0.1)
        #expect(near.normal == SIMD3(0, 0, 1))
        #expect(missed == nil)
    }

    @Test(arguments: [(-2.5, 10, 0, 0), (-0.5, 10, 1, 1), (0.5, 30, 0, 0), (2.5, 30, 1, 1), (3.5, 40, 0, 0)] as [(Double, Int, UInt32, Int)]) func objectsOfOneMeshKeepTheirOwnPartsAndSlots(
        x: Double, object: Int, part: UInt32, slot: Int
    ) async throws {
        let stage = try Stage()
        let pair = try await stage.boxes([.zero, SIMD3(2, 0, 0)], slots: [0, 1], parts: [0, 1])
        let single = try await stage.boxes([.zero])
        let hit = try await stage.hit(
            [
                ModelObject(id: 10, mesh: pair, transform: .moved(-3, 0, 0)), ModelObject(id: 20, mesh: pair, transform: .moved(-3, 0, 3), isHidden: true),
                ModelObject(id: 40, mesh: single, transform: .moved(3, 0, 1)), ModelObject(id: 30, mesh: pair)
            ], at: x)
        #expect(hit?.object == object)
        #expect(hit?.part == part)
        #expect(hit?.face == .surface(slot: slot))
    }

    @Test(arguments: [(-0.5, 1), (0.5, 2)] as [(Double, Int)]) func aCutBetweenTouchingObjectsNamesEachOnItsOwnSide(x: Double, object: Int) async throws {
        let stage = try Stage()
        let box = try await stage.boxes([.zero])
        let section = ModelSection([try .facing(SIMD3(1, 0, 0), through: SIMD3(3, 0, 0)), try .facing(SIMD3(0, 0, 1), through: SIMD3(0, 0, 0.25))])
        let hit = try #require(try await stage.hit([ModelObject(id: 1, mesh: box, transform: .moved(-1, 0, 0)), ModelObject(id: 2, mesh: box)], at: x, section: section))
        #expect(hit.object == object)
        #expect(hit.face == .cut(plane: 1))
        #expect(hit.normal == SIMD3(0, 0, 1))
        #expect(abs(hit.position.z - 0.25) < 1e-4)
    }

    @Test(arguments: [(0.5, 0), (2.5, 1)] as [(Double, UInt32)]) func aCutNamesThePartItRunsThrough(x: Double, part: UInt32) async throws {
        let stage = try Stage()
        let pair = try await stage.boxes([.zero, SIMD3(2, 0, 0)], parts: [0, 1])
        let hit = try await stage.hit([ModelObject(id: 1, mesh: pair)], at: x, section: ModelSection([try .facing(SIMD3(0, 0, 1), through: SIMD3(0, 0, 0.5))]))
        #expect(hit?.part == part)
        #expect(hit?.face == .cut(plane: 0))
    }

    @Test func aSiteFarFromTheOriginIsHitWhereItStands() async throws {
        let stage = try Stage()
        let site = SIMD3<Double>(4e6, 5e6, 0)
        let hit = try #require(try await stage.hit([ModelObject(id: 1, mesh: stage.boxes([.zero]), transform: .moved(site.x, site.y, site.z))], at: 0.75, around: site))
        #expect(simd_distance(hit.position - site, SIMD3(0.8125, 0.4375, 1)) < 1e-4)
    }

    @Test(arguments: [([0, 0, 0], 2), ([1, 0, 0], 0), ([0, 1, 0], 1), ([1, 1, 0], 1)]) func overlappingObjectsAreCutByPrecedenceThenByTheirOrderInTheScene(precedences: [Int], shown: Int) async throws
    {
        let stage = try Stage()
        let (shared, single) = (try await stage.boxes([.zero]), try await stage.boxes([.zero]))
        let objects = zip([shared, single, shared], precedences).enumerated().map { index, member in ModelObject(id: index, mesh: member.0, precedence: member.1) }
        let hit = try await stage.hit(objects, at: 0.5, section: ModelSection([try .facing(SIMD3(0, 0, 1), through: SIMD3(0, 0, 0.5))]))
        #expect(hit?.object == shown)
    }

    @Test(arguments: [(.beyondEveryPlane, -0.5, 1), (.beyondEveryPlane, 0.5, 0.5), (.beyondAnyPlane, -0.5, 0.5), (.beyondAnyPlane, 0.5, nil)] as [(SectionRemoval, Double, Double?)])
    func planesTakeAwayTheirCornerOrAllThatLiesBeyondAny(removal: SectionRemoval, x: Double, height: Double?) async throws {
        let stage = try Stage()
        let box = try await stage.boxes([.zero])
        let section = ModelSection([try .facing(SIMD3(1, 0, 0), through: .zero), try .facing(SIMD3(0, 0, 1), through: SIMD3(0, 0, 0.5))], removal: removal)
        let hit = try await stage.hit([ModelObject(id: 1, mesh: box, transform: .moved(-1, 0, 0)), ModelObject(id: 2, mesh: box)], at: x, section: section)
        #expect(hit.map { hit in (hit.position.z * 1_000).rounded() / 1_000 } == height)
    }

    @Test(arguments: [(.enclosed, 1, .cut(plane: 0), 0.5), (.empty, 2, .surface(slot: 0), 0)] as [(SectionFill, Int, ModelHit.Face, Double)]) func wallsWithoutEndsAreFilledWhereTheirCutCloses(
        fill: SectionFill, object: Int, face: ModelHit.Face, height: Double
    ) async throws {
        let stage = try Stage()
        let (walls, floor) = (try await stage.boxes([.zero], sides: 2..<6), try await stage.boxes([.zero], sides: 0..<1))
        let objects = [ModelObject(id: 1, mesh: walls, fill: fill), ModelObject(id: 2, mesh: floor)]
        let hit = try #require(try await stage.hit(objects, at: 0.5, section: ModelSection([try .facing(SIMD3(0, 0, 1), through: SIMD3(0, 0, 0.5))])))
        #expect(hit.object == object)
        #expect(hit.face == face)
        #expect(abs(hit.position.z - height) < 1e-4)
        #expect(hit.normal == SIMD3(0, 0, 1))
    }

    @Test(
        arguments: [
            ([], SIMD3(0, 0, 1)), ([SurfaceLayers(objects: [2], tint: SIMD4(1, 1, 1, 0.5))], SIMD3(0.25, 0, 0.75)),
            ([SurfaceLayers(objects: [1], keepsSurfaces: true, tint: SIMD4(1, 1, 1, 0.5), hidden: 1)], SIMD3(0.75, 0, 0.25))
        ] as [([SurfaceLayers], SIMD3<Float>)]) func aLayerShowsWhatItsObjectHidesOrWhatHidesItsObject(layers: [SurfaceLayers], expected: SIMD3<Float>) async throws
    {
        let stage = try Stage()
        let box = try await stage.boxes([.zero])
        let objects = [ModelObject(id: 1, mesh: box, colors: [SIMD4(1, 0, 0, 1)]), ModelObject(id: 2, mesh: box, transform: .moved(0, 0, 2), colors: [SIMD4(0, 0, 1, 1)])]
        let color = try await stage.picture(of: objects, as: ModelStyle(surface: .plain, layers: layers)).raster(.rgba32)[36, 28]
        #expect(simd_distance(simd_make_float3(color), expected) < 0.002)
    }
}
