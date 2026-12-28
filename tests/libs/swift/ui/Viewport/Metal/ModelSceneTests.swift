internal import Concurrency
internal import CoreGraphics
internal import Effects
internal import IdentifiedCollections
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import ShadingLayout
internal import TestSupport
internal import Testing
internal import ViewportLayout
internal import simd

@testable internal import Viewport

// --- [FIXTURES] ------------------------------------------------------------------------

private struct Stage {
    static let height = 8.0
    static let pixels = 64

    let device: any MTLDevice

    init() throws { device = try GPU.current.device }

    func boxes(
        _ lows: [SIMD3<Float>], size: SIMD3<Float> = .one, sides: Range<Int> = 0..<6, colors: MeshAttribute<SIMD4<Float>>? = nil, slots: [UInt32] = [], parts: [UInt32] = []
    ) async throws -> SurfaceMesh {
        let faces: [[UInt32]] = [[0, 2, 3, 1], [4, 5, 7, 6], [0, 1, 5, 4], [2, 6, 7, 3], [0, 4, 6, 2], [1, 3, 7, 5]]
        let positions = lows.flatMap { low in (0..<8).map { corner in low + size * SIMD3(Float(corner & 1), Float(corner >> 1 & 1), Float(corner >> 2 & 1)) } }
        let triangles = lows.indices.flatMap { box in faces[sides].flatMap { face in [0, 1, 2, 0, 2, 3].map { corner in UInt32(8 * box) + face[corner] } } }
        func spread(_ column: [UInt32]) -> [UInt32] { column.flatMap { value in repeatElement(value, count: 2 * sides.count) } }
        return try await SurfaceMesh(positions: .single(positions), triangles: triangles, colors: colors, slots: spread(slots), parts: spread(parts), on: device)
    }

    func pose(around center: SIMD3<Double> = .zero) throws -> CameraPose {
        try #require(CameraPose(eye: center + SIMD3(0, 0, 10), target: center, up: SIMD3(0, 1, 0), lens: .parallel(height: Self.height)))
    }

    func hits(_ objects: [ModelObject], at x: Double, _ y: Double = 0.5, around center: SIMD3<Double> = .zero, through style: ModelStyle = ModelStyle()) async throws -> [ModelHit] {
        try await ModelScene(IdentifiedArray(uniqueElements: objects)).hits(
            at: SIMD2(0.5 + x / Self.height, 0.5 - y / Self.height), from: pose(around: center), width: Self.pixels, height: Self.pixels, through: style)
    }

    func pictures(of scenes: [ModelScene], as style: ModelStyle, from eye: CameraPose? = nil, across sizes: [Int] = [Self.pixels]) async throws -> [any MTLTexture] {
        let (session, ring, pose) = (ComputeEffectSession(device: device), try FrameRing(device: device, depth: .double), try eye ?? pose())
        let frames = try await scenes.enumerated().map { index, scene in (scene: scene, size: sizes[index % sizes.count]) }.concurrentMap(maxConcurrent: 1) { scene, size in
            let output = try device.output(.rgba32, size, size)
            let ticket = try await ring.submit { graph throws(RenderingError) in
                let frame = EffectFrame(covering: output, context: EffectContext(time: 0, destination: .extendedLinearSRGB))
                try scene.encode(style, from: pose, into: EffectTextures(destination: output, session: session), in: frame, graph: &graph)
            }
            return (output: output, ticket: ticket)
        }
        return try await frames.concurrentMap(maxConcurrent: 1) { output, ticket in
            _ = try await ticket.completion()
            return output
        }
    }

    func settled(_ scene: ModelScene, as style: ModelStyle, from poses: [CameraPose]) async throws -> (picture: any MTLTexture, frames: Int) {
        let (session, ring) = (ComputeEffectSession(device: device), try FrameRing(device: device, depth: .double))
        let output = try device.output(.rgba32, Self.pixels, Self.pixels)
        func drawn(after frames: Int) async throws -> Int {
            var refining: [Bool] = []
            let ticket = try await ring.submit { graph throws(RenderingError) in
                let frame = EffectFrame(covering: output, context: EffectContext(time: 0, destination: .extendedLinearSRGB))
                refining = try poses.map { pose throws(RenderingError) in try scene.encode(style, from: pose, into: EffectTextures(destination: output, session: session), in: frame, graph: &graph) }
            }
            _ = try await ticket.completion()
            return try await refining.contains(true) && frames < 64 ? drawn(after: frames + 1) : frames + 1
        }
        return (output, try await drawn(after: 0))
    }

    func color(_ picture: any MTLTexture, at x: Double, _ y: Double = 0.5) throws -> SIMD3<Float> {
        let (middle, scale) = (Double(picture.width) / 2, Double(picture.width) / Self.height)
        return simd_make_float3(try picture.raster(.rgba32)[Int(middle + x * scale), Int(middle - y * scale)])
    }
}

extension simd_double4x4 {
    fileprivate static func moved(_ x: Double, _ y: Double, _ z: Double) -> Self { Self(columns: (SIMD4(1, 0, 0, 0), SIMD4(0, 1, 0, 0), SIMD4(0, 0, 1, 0), SIMD4(x, y, z, 1))) }
}

extension ModelPlane { fileprivate static func facing(_ normal: SIMD3<Double>, through origin: SIMD3<Double>) throws -> Self { try #require(Self(origin: origin, normal: normal)) } }

private let paints: IdentifiedArrayOf<ModelMaterial> = [
    ModelMaterial(id: 50, color: SIMD4(1, 0, 0, 1)), ModelMaterial(id: 60, color: SIMD4(0, 0, 1, 1)), ModelMaterial(id: 70, color: SIMD4(0, 1, 0, 1))
]

private struct Flood: ChartLayer {
    let color: SIMD4<Double>

    func passes(on page: ChartPage, graph _: inout PassGraph) throws(RenderingError) -> [Pass] {
        [.render(into: page.target, clear: MTLClearColorMake(color.x, color.y, color.z, color.w), label: "Flood")]
    }
}

private func hours(of suns: Int) -> SurfaceAppearance {
    var scale = ColorScale(0...1, colors: [SIMD4(1, 0, 0, 1), SIMD4(1, 0, 0, 1), SIMD4(0, 0, 1, 1), SIMD4(0, 0, 1, 1)])
    scale.missing.color = SIMD4(0, 1, 0, 1)
    return .exposed(SurfaceExposure(.suns((0..<suns).map { _ in SurfaceExposure.Sun(toward: SIMD3(0, 0, 1), light: 1 / Float(suns)) })), scale)
}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.gpu) struct ModelSceneTests {
    // --- [PICKING]

    @Test func aClickNamesTheObjectNearestTheEyeAndTheVeryPlace() async throws {
        let stage = try Stage()
        let box = try await stage.boxes([.zero])
        let objects = [ModelObject(id: 7, mesh: box), ModelObject(id: 3, mesh: box, transform: .moved(0.5, 0, 2))]
        let near = try #require(try await stage.hits(objects, at: 0.77).first)
        let far = try #require(try await stage.hits(objects, at: 0.27).first)
        let missed = try await stage.hits(objects, at: -0.3)
        #expect([near.object, far.object] == [3, 7])
        #expect(simd_distance(near.position, SIMD3(0.77, 0.5, 3)) < 1e-4)
        #expect(simd_distance(far.position, SIMD3(0.27, 0.5, 1)) < 1e-4)
        #expect(near.normal == SIMD3(0, 0, 1))
        #expect(missed.isEmpty)
    }

    @Test(arguments: [(-2.5, 10, 0, 0, 60), (-0.5, 10, 1, 1, 50), (0.5, 30, 0, 0, 60), (2.5, 30, 1, 1, 60), (3.5, 40, 0, 0, nil)] as [(Double, Int, UInt32, Int, Int?)])
    func objectsOfOneMeshKeepTheirOwnPartsSlotsAndMaterials(x: Double, object: Int, part: UInt32, slot: Int, material: Int?) async throws {
        let stage = try Stage()
        let pair = try await stage.boxes([.zero, SIMD3(2, 0, 0)], slots: [0, 1], parts: [0, 1])
        let single = try await stage.boxes([.zero])
        let hit = try await stage.hits(
            [
                ModelObject(id: 10, mesh: pair, transform: .moved(-3, 0, 0), materials: [60, 50]), ModelObject(id: 20, mesh: pair, transform: .moved(-3, 0, 3), isHidden: true),
                ModelObject(id: 40, mesh: single, transform: .moved(3, 0, 1)), ModelObject(id: 30, mesh: pair, materials: [60])
            ], at: x
        ).first
        #expect(hit?.object == object)
        #expect(hit?.part == part)
        #expect(hit?.face == .surface(slot: slot))
        #expect(hit?.material == material)
    }

    @Test func aSiteFarFromTheOriginIsHitWhereItStands() async throws {
        let stage = try Stage()
        let site = SIMD3<Double>(4e6, 5e6, 0)
        let hit = try #require(try await stage.hits([ModelObject(id: 1, mesh: stage.boxes([.zero]), transform: .moved(site.x, site.y, site.z))], at: 0.77, around: site).first)
        #expect(simd_distance(hit.position - site, SIMD3(0.77, 0.5, 1)) < 1e-4)
    }

    @Test(arguments: [(0.27, 2, 1), (0.6, 1, 1)] as [(Double, Int, Int)]) func aWireThinnerThanAPixelIsHitBesideItAndAWallIsNot(x: Double, wired: Int, walled: Int) async throws {
        let stage = try Stage()
        let floor = try await stage.boxes([SIMD3(-2, -2, 0)], size: SIMD3(4, 4, 1))
        let wire = try await stage.boxes([SIMD3(0.2, -2, 2)], size: SIMD3(0.02, 4, 0.02))
        let wall = try await stage.boxes([SIMD3(-1.8, -2, 2)], size: SIMD3(2.02, 4, 1))
        let (thin, wide) = (
            try await stage.hits([ModelObject(id: 1, mesh: floor), ModelObject(id: 2, mesh: wire)], at: x),
            try await stage.hits([ModelObject(id: 1, mesh: floor), ModelObject(id: 2, mesh: wall)], at: x)
        )
        #expect(thin.first?.object == wired)
        #expect(wide.first?.object == walled)
    }

    @Test(arguments: [(0.5, [1, 2]), (-0.5, [2])] as [(Double, [Int])]) func aClickThroughGlassNamesWhatStandsBehindBeforeTheGlass(x: Double, seen: [Int]) async throws {
        let stage = try Stage()
        let (pipe, pane) = (try await stage.boxes([.zero]), try await stage.boxes([SIMD3(-1, 0, 2)], size: SIMD3(2, 1, 0.1)))
        let hits = try await stage.hits([ModelObject(id: 1, mesh: pipe), ModelObject(id: 2, mesh: pane)], at: x, through: ModelStyle(layers: [SurfaceLayers(objects: [2])]))
        #expect(hits.map(\.object) == seen)
    }

    @Test(arguments: [(-1.45, [.boundary], 0, 3), (-1.45, [], 0, 1), (-1.45, [.boundary], 2, 1), (-1, [.boundary], 0, nil)] as [(Double, viewport_line_flags, Double, Int?)])
    func aClickNamesALineOfItsOwnWhereItIsDrawnAndInView(y: Double, kinds: viewport_line_flags, height: Double, object: Int?) async throws {
        let stage = try Stage()
        let wall = try await stage.boxes([SIMD3(-1, -2, -1.5)], size: SIMD3(2, 0.8, 1))
        let grid = try await SurfaceMesh(positions: .double([SIMD3(-2, -1.5, 0), SIMD3(2, -1.5, 0)]), triangles: [], lines: [SIMD2(0, 1)], on: stage.device)
        let objects = [ModelObject(id: 1, mesh: wall, transform: .moved(0, 0, height)), ModelObject(id: 3, mesh: grid)]
        let hit = try await stage.hits(objects, at: 0.3, y, through: ModelStyle(lines: ModelLines([ModelPen(kinds)]))).first
        #expect(hit?.object == object)
        #expect(hit?.object != 3 || hit?.face == .line && simd_distance(hit?.position ?? .zero, SIMD3(0.3, -1.5, 0)) < 1e-6)
    }

    // --- [CUTS]

    @Test(arguments: [(-0.5, 1), (0.5, 2)] as [(Double, Int)]) func aCutBetweenTouchingObjectsNamesEachOnItsOwnSide(x: Double, object: Int) async throws {
        let stage = try Stage()
        let box = try await stage.boxes([.zero])
        let section = ModelSection([try .facing(SIMD3(1, 0, 0), through: SIMD3(3, 0, 0)), try .facing(SIMD3(0, 0, 1), through: SIMD3(0, 0, 0.25))])
        let objects = [ModelObject(id: 1, mesh: box, transform: .moved(-1, 0, 0)), ModelObject(id: 2, mesh: box, cutMaterial: 70)]
        let hit = try #require(try await stage.hits(objects, at: x, through: ModelStyle(section: section)).first)
        #expect(hit.object == object)
        #expect(hit.face == .cut(plane: 1))
        #expect(hit.material == (object == 2 ? 70 : nil))
        #expect(hit.normal == SIMD3(0, 0, 1))
        #expect(abs(hit.position.z - 0.25) < 1e-4)
    }

    @Test(arguments: [(0.5, 0), (2.5, 1)] as [(Double, UInt32)]) func aCutNamesThePartItRunsThrough(x: Double, part: UInt32) async throws {
        let stage = try Stage()
        let pair = try await stage.boxes([.zero, SIMD3(2, 0, 0)], parts: [0, 1])
        let style = ModelStyle(section: ModelSection([try .facing(SIMD3(0, 0, 1), through: SIMD3(0, 0, 0.5))]))
        let hit = try await stage.hits([ModelObject(id: 1, mesh: pair)], at: x, through: style).first
        #expect(hit?.part == part)
        #expect(hit?.face == .cut(plane: 0))
    }

    @Test(arguments: [([0, 0, 0], 2), ([1, 0, 0], 0), ([0, 1, 0], 1), ([1, 1, 0], 1)]) func overlappingObjectsAreCutByPrecedenceThenByTheirOrderInTheScene(precedences: [Int], shown: Int) async throws
    {
        let stage = try Stage()
        let (shared, single) = (try await stage.boxes([.zero]), try await stage.boxes([.zero, SIMD3(0, 3, 0)]))
        let objects = zip([shared, single, shared], precedences).enumerated().map { index, member in ModelObject(id: index, mesh: member.0, precedence: member.1) }
        let hit = try await stage.hits(objects, at: 0.5, through: ModelStyle(section: ModelSection([try .facing(SIMD3(0, 0, 1), through: SIMD3(0, 0, 0.5))]))).first
        #expect(hit?.object == shown)
    }

    @Test(arguments: [(.beyondEveryPlane, -0.5, 1), (.beyondEveryPlane, 0.5, 0.5), (.beyondAnyPlane, -0.5, 0.5), (.beyondAnyPlane, 0.5, nil)] as [(SectionRemoval, Double, Double?)])
    func planesTakeAwayTheirCornerOrAllThatLiesBeyondAny(removal: SectionRemoval, x: Double, height: Double?) async throws {
        let stage = try Stage()
        let box = try await stage.boxes([.zero])
        let section = ModelSection([try .facing(SIMD3(1, 0, 0), through: .zero), try .facing(SIMD3(0, 0, 1), through: SIMD3(0, 0, 0.5))], removal: removal)
        let objects = [ModelObject(id: 1, mesh: box, transform: .moved(-1, 0, 0)), ModelObject(id: 2, mesh: box)]
        let hit = try await stage.hits(objects, at: x, through: ModelStyle(section: section)).first
        #expect(hit.map { hit in (hit.position.z * 1_000).rounded() / 1_000 } == height)
    }

    @Test(arguments: [(.enclosed, 1, .cut(plane: 0), 0.5), (.empty, 2, .surface(slot: 0), 0)] as [(SectionFill, Int, ModelHit.Face, Double)]) func wallsWithoutEndsAreFilledWhereTheirCutCloses(
        fill: SectionFill, object: Int, face: ModelHit.Face, height: Double
    ) async throws {
        let stage = try Stage()
        let (walls, floor) = (try await stage.boxes([.zero], sides: 2..<6), try await stage.boxes([.zero], sides: 0..<1))
        let objects = [ModelObject(id: 1, mesh: walls, fill: fill), ModelObject(id: 2, mesh: floor)]
        let style = ModelStyle(section: ModelSection([try .facing(SIMD3(0, 0, 1), through: SIMD3(0, 0, 0.5))]))
        let hit = try #require(try await stage.hits(objects, at: 0.5, through: style).first)
        #expect(hit.object == object)
        #expect(hit.face == face)
        #expect(abs(hit.position.z - height) < 1e-4)
        #expect(hit.normal == SIMD3(0, 0, 1))
    }

    @Test func earthIsFilledUnderACutWhoseLineLiesOutsideTheView() async throws {
        let stage = try Stage()
        let ground = try await stage.boxes([SIMD3(-50, 19, -50)], size: SIMD3(100, 1, 100), sides: 3..<4)
        let style = ModelStyle(section: ModelSection([try .facing(SIMD3(0, 0, 1), through: SIMD3(0, 0, 0.5))]))
        let hit = try await stage.hits([ModelObject(id: 1, mesh: ground, fill: .below)], at: 0.5, through: style).first
        #expect(hit?.face == .cut(plane: 0))
    }

    // --- [LINES]

    @Test(
        arguments: [(-0.94, 0.5, SIMD3(1, 0, 0)), (0.06, 0.5, SIMD3(1, 0, 0)), (0.27, 0.5, SIMD3(0, 0, 1)), (0.56, 0.5, SIMD3(0, 1, 0)), (1, -1.44, SIMD3(1, 0, 0))] as [(Double, Double, SIMD3<Float>)]
    ) func aLineIsInkedApartWhereASurfaceStandsBeforeIt(x: Double, y: Double, color: SIMD3<Float>) async throws {
        let stage = try Stage()
        let (back, front) = (try await stage.boxes([SIMD3(-1, 0, 0)], size: SIMD3(1.5, 1, 1)), try await stage.boxes([SIMD3(0, 0, 2)]))
        let drawn = try await SurfaceMesh(positions: .double([SIMD3(-2, -1.5, 0), SIMD3(2, -1.5, 0)]), triangles: [], lines: [SIMD2(0, 1)], on: stage.device)
        let scene = ModelScene([ModelObject(id: 1, mesh: back, materials: [60]), ModelObject(id: 2, mesh: front, materials: [60]), ModelObject(id: 3, mesh: drawn)], materials: paints)
        let pen = ModelPen([.crease, .boundary], visible: ModelPen.Stroke(width: 2, ink: .color(SIMD4(1, 0, 0, 1))), hidden: ModelPen.Stroke(width: 2, ink: .color(SIMD4(0, 1, 0, 1))))
        let picture = try #require(try await stage.pictures(of: [scene], as: ModelStyle(surface: .plain, lines: ModelLines([pen]))).first)
        #expect(simd_distance(try stage.color(picture, at: x, y), color) < 0.02)
    }

    @Test func aLevelWithoutAnIntervalStandsAtItsOwnValueAndTooManyAreRefused() async throws {
        let stage = try Stage()
        let corners = [SIMD3<Float>(0, 0, 0), SIMD3(3, 0, 0), SIMD3(3, 1, 0), SIMD3(0, 1, 0)]
        let mesh = try await SurfaceMesh(positions: .single(corners), triangles: [0, 1, 2, 0, 2, 3], values: corners.map(\.x), on: stage.device)
        let scene = ModelScene([ModelObject(id: 1, mesh: mesh, materials: [60])], materials: paints)
        func style(every interval: Float) -> ModelStyle {
            let pen = ModelPen(.level, visible: ModelPen.Stroke(width: 2, ink: .color(SIMD4(1, 0, 0, 1))))
            return ModelStyle(surface: .plain, lines: ModelLines([pen], levels: [.value(1...2, every: interval)]))
        }
        let picture = try #require(try await stage.pictures(of: [scene], as: style(every: .infinity)).first)
        #expect(simd_distance(try stage.color(picture, at: 1.06), SIMD3(1, 0, 0)) < 0.02)
        #expect(simd_distance(try stage.color(picture, at: 2.06), SIMD3(0, 0, 1)) < 0.02)
        await #expect(throws: RenderingError.self) { try await stage.pictures(of: [scene], as: style(every: 0.000_1)) }
    }

    @Test(arguments: [0.06, 2.06]) func aCutOutlinesEveryPartOfAnObject(x: Double) async throws {
        let stage = try Stage()
        let pair = try await stage.boxes([.zero, SIMD3(2, 0, 0)], parts: [0, 1])
        let section = ModelSection([try .facing(SIMD3(0, 0, 1), through: SIMD3(0, 0, 0.5))])
        let lines = ModelLines([ModelPen(.cut, visible: ModelPen.Stroke(width: 2, ink: .color(SIMD4(1, 0, 0, 1))))])
        let scene = ModelScene([ModelObject(id: 1, mesh: pair, materials: [60])], materials: paints)
        let picture = try #require(try await stage.pictures(of: [scene], as: ModelStyle(surface: .plain, section: section, lines: lines)).first)
        #expect(simd_distance(try stage.color(picture, at: x), SIMD3(1, 0, 0)) < 0.02)
    }

    // --- [PICTURES]

    @Test(
        arguments: [
            ([], SIMD3(0, 0, 1)), ([SurfaceLayers(objects: [2], tint: SIMD4(1, 1, 1, 0.5))], SIMD3(0.25, 0, 0.75)),
            ([SurfaceLayers(objects: [1], keepsSurfaces: true, tint: SIMD4(1, 1, 1, 0.5), hidden: 1)], SIMD3(0.75, 0, 0.25))
        ] as [([SurfaceLayers], SIMD3<Float>)]) func aLayerShowsWhatItsObjectHidesOrWhatHidesItsObject(layers: [SurfaceLayers], expected: SIMD3<Float>) async throws
    {
        let stage = try Stage()
        let box = try await stage.boxes([.zero])
        let scene = ModelScene([ModelObject(id: 1, mesh: box, materials: [50]), ModelObject(id: 2, mesh: box, transform: .moved(0, 0, 2), materials: [60])], materials: paints)
        let picture = try #require(try await stage.pictures(of: [scene], as: ModelStyle(surface: .plain, layers: layers)).first)
        #expect(simd_distance(try stage.color(picture, at: 0.56), expected) < 0.002)
    }

    @Test(arguments: [(1, SIMD3(0, 0, -4)), (2, SIMD3(4, 0, 0.6)), (3, SIMD3(-3, 3, -3)), (1, SIMD3(0, -4, 0.4))] as [(Int, SIMD3<Double>)]) func aWideLensShowsAndNamesWhatStandsBesideAndBehindTheEye(
        object: Int, center: SIMD3<Double>
    ) async throws {
        let stage = try Stage()
        let box = try await stage.boxes([SIMD3(repeating: -0.5)])
        let pose = try #require(CameraPose(eye: .zero, target: SIMD3(0, 0, -1), up: SIMD3(0, 1, 0), lens: .fisheye(height: 1.3 * .pi)))
        let scene = ModelScene([ModelObject(id: object, mesh: box, transform: .moved(center.x, center.y, center.z), materials: [60])], materials: paints)
        let place = try #require(Camera(pose, aspect: 1)?.place(of: center))
        let picture = try #require(try await stage.pictures(of: [scene], as: ModelStyle(surface: .plain), from: pose, across: [128]).first)
        let hit = try #require(try await scene.hits(at: place, from: pose, width: 128, height: 128).first)
        let shown = simd_make_float3(try picture.raster(.rgba32)[Int(128 * place.x), Int(128 * place.y)])
        #expect(simd_distance(shown, SIMD3(0, 0, 1)) < 0.01)
        #expect(hit.object == object)
        #expect(simd_distance(simd_normalize(hit.position), simd_normalize(center)) < 1e-3)
        #expect(simd_reduce_max(simd_abs(hit.position - center)) < 0.5001)
    }

    @Test func aParallelViewWithABendingLensIsRefused() async throws {
        let stage = try Stage()
        let scene = ModelScene([ModelObject(id: 1, mesh: try await stage.boxes([.zero]))])
        var pose = try stage.pose()
        pose.lens.projection.distortion.k1 = 0.1
        let bent = pose
        let refused = await Result { () async throws(RenderingError) in try await scene.hits(at: SIMD2(0.5, 0.5), from: bent, width: 64, height: 64) }
        #expect(throws: RenderingError.self) { try refused.get() }
    }

    @Test(arguments: [2.0, 4_000_000]) func twoCamerasInOneFrameEachShowTheirOwnPlace(away: Double) async throws {
        let stage = try Stage()
        let box = try await stage.boxes([.zero])
        let scene = ModelScene([ModelObject(id: 1, mesh: box, materials: [50]), ModelObject(id: 2, mesh: box, transform: .moved(away, 0, 0), materials: [60])], materials: paints)
        let (session, ring) = (ComputeEffectSession(device: stage.device), try FrameRing(device: stage.device, depth: .double))
        let views = try [SIMD3<Double>.zero, SIMD3(away, 0, 0)].map { center in (pose: try stage.pose(around: center), output: try stage.device.output(.rgba32, Stage.pixels, Stage.pixels)) }
        let ticket = try await ring.submit { graph throws(RenderingError) in
            _ = try views.map { pose, output throws(RenderingError) in
                let frame = EffectFrame(covering: output, context: EffectContext(time: 0, destination: .extendedLinearSRGB))
                try scene.encode(ModelStyle(surface: .plain), from: pose, into: EffectTextures(destination: output, session: session), in: frame, graph: &graph)
            }
        }
        _ = try await ticket.completion()
        #expect(simd_distance(try stage.color(views[0].output, at: 0.56), SIMD3(1, 0, 0)) < 0.01)
        #expect(simd_distance(try stage.color(views[1].output, at: 0.56), SIMD3(0, 0, 1)) < 0.01)
    }

    @Test func aResizedViewFollowsAnObjectThatMovesChangesItsMaterialAndHides() async throws {
        let stage = try Stage()
        let (box, pair) = (try await stage.boxes([.zero]), try await stage.boxes([SIMD3(0, 2, 0), SIMD3(0, 2, 2)]))
        let first = ModelScene(
            [ModelObject(id: 1, mesh: box, materials: [50]), ModelObject(id: 2, mesh: pair, materials: [60]), ModelObject(id: 3, mesh: box, transform: .moved(-3, 0, 0), materials: [70])],
            materials: paints)
        var (moved, painted, hidden) = (first, first, first)
        moved.objects[id: 1]?.transform = .moved(2, 0, 0)
        painted.objects[id: 1]?.materials = [70]
        hidden.objects[id: 1]?.isHidden = true
        let pictures = try await stage.pictures(of: [first, moved, painted, hidden, first], as: ModelStyle(surface: .plain), across: [64, 96, 72, 80])
        let (red, blue, green, none) = (SIMD3<Float>(1, 0, 0), SIMD3<Float>(0, 0, 1), SIMD3<Float>(0, 1, 0), SIMD3<Float>.zero)
        func shows(_ colors: [SIMD3<Float>], at x: Double, _ y: Double = 0.5) throws -> Bool {
            try zip(pictures, colors).allSatisfy { picture, color in simd_distance(try stage.color(picture, at: x, y), color) < 0.01 }
        }
        #expect(try shows([red, none, green, none, red], at: 0.56))
        #expect(try shows([none, red, none, none, none], at: 2.56))
        #expect(try shows(Array(repeating: blue, count: 5), at: 0.56, 2.5))
        #expect(try shows(Array(repeating: green, count: 5), at: -2.44))
    }

    @Test(arguments: [(1, SIMD3(0.28125, 0, 1)), (0.5, SIMD3(0.5, 1, 1))] as [(Double, SIMD3<Float>)]) func aScanMultipliesItsMaterialAndLeavesACutAlone(
        height: Double, color: SIMD3<Float>
    ) async throws {
        let stage = try Stage()
        let box = try await stage.boxes([.zero], colors: .vertices((0..<8).map { corner in SIMD4(Float(corner & 1), 0, 1, 1) }))
        let scene = ModelScene([ModelObject(id: 1, mesh: box, materials: [80])], materials: [ModelMaterial(id: 80, color: SIMD4(0.5, 1, 1, 1))])
        let style = ModelStyle(surface: .plain, section: ModelSection([try .facing(SIMD3(0, 0, 1), through: SIMD3(0, 0, height + 0.001))]))
        let picture = try #require(try await stage.pictures(of: [scene], as: style).first)
        #expect(simd_distance(try stage.color(picture, at: 0.56), color) < 0.002)
    }

    @Test(arguments: [(-0.5, SIMD3(1, 0, 0)), (0.5, SIMD3(0, 0, 1)), (2.5, SIMD3(0, 1, 0))] as [(Double, SIMD3<Float>)]) func aCutIsInkedByTheMaterialItOpens(x: Double, ink: SIMD3<Float>) async throws
    {
        let stage = try Stage()
        let box = try await stage.boxes([.zero])
        let low = try await stage.boxes([.zero], size: SIMD3(1, 1, 0.25))
        let scene = ModelScene(
            [
                ModelObject(id: 1, mesh: box, transform: .moved(-1, 0, 0), materials: [50]), ModelObject(id: 2, mesh: box, materials: [60]),
                ModelObject(id: 3, mesh: low, transform: .moved(2, 0, 0), materials: [70])
            ], materials: [ModelMaterial(id: 50), ModelMaterial(id: 60), ModelMaterial(id: 70, color: SIMD4(0, 1, 0, 1))])
        let marks = SurfaceMarks(
            [
                .init(.lines, ink: SIMD4(1, 0, 0, 1), material: 50, faces: .cut(by: 0)), .init(.lines, ink: SIMD4(0, 0, 1, 1), material: 60, faces: .cut(by: 0)),
                .init(.lines, ink: SIMD4(1, 1, 1, 1), material: 70, faces: .cut(by: 0))
            ], tone: .full)
        let style = ModelStyle(surface: .plain, marks: [marks], section: ModelSection([try .facing(SIMD3(0, 0, 1), through: SIMD3(0, 0, 0.5))]))
        let picture = try #require(try await stage.pictures(of: [scene], as: style).first)
        #expect(simd_distance(try stage.color(picture, at: x + 0.06), ink) < 0.01)
    }

    @Test(arguments: [(0.5, SIMD3(1, 0, 0)), (2.5, SIMD3(0, 0, 1)), (-1.5, .zero)] as [(Double, SIMD3<Float>)]) func aMeasuredViewColorsEachObjectByItsOwnHeight(
        x: Double, color: SIMD3<Float>
    ) async throws {
        let stage = try Stage()
        let (low, high) = (try await stage.boxes([.zero], size: SIMD3(1, 1, 0.5)), try await stage.boxes([.zero], size: SIMD3(1, 1, 1.5)))
        let scale = ColorScale(0...2, colors: [SIMD4(1, 0, 0, 1), SIMD4(1, 0, 0, 1), SIMD4(0, 0, 1, 1), SIMD4(0, 0, 1, 1)])
        let style = ModelStyle(surface: .measured(.height(along: SIMD3(0, 0, 1), from: .zero), scale))
        let picture = try #require(try await stage.pictures(of: [ModelScene([ModelObject(id: 1, mesh: low), ModelObject(id: 2, mesh: high, transform: .moved(2, 0, 0))])], as: style).first)
        #expect(simd_distance(try stage.color(picture, at: x), color) < 0.01)
    }

    @Test(arguments: [(2, 0.56, SIMD3(0, 1, 0)), (-1, 0.56, SIMD3(1, 0, 0)), (-1, 1.56, SIMD3(0, 1, 0)), (2, 2.56, .zero)] as [(Double, Double, SIMD3<Float>)]) func aChartStandsBeforeOrBehindTheModel(
        height: Double, x: Double, color: SIMD3<Float>
    ) async throws {
        let stage = try Stage()
        let plane = try #require(ModelPlane(origin: SIMD3(0, 0, height), normal: SIMD3(0, 0, 1), across: SIMD3(1, 0, 0)))
        let chart = ModelChart(
            frame: ChartFrame(across: ChartAxis(from: 0, to: 1), up: ChartAxis(from: 0, to: 1)), layers: [Flood(color: SIMD4(0, 1, 0, 1))], plane: plane, size: SIMD2(2, 1),
            page: CGSize(width: 200, height: 100))
        let scene = ModelScene([ModelObject(id: 1, mesh: try await stage.boxes([.zero]), materials: [50])], materials: paints, charts: [chart])
        let picture = try #require(try await stage.pictures(of: [scene], as: ModelStyle(surface: .plain)).first)
        #expect(simd_distance(try stage.color(picture, at: x), color) < 0.01)
    }

    @Test(arguments: [0, 0.4] as [Float]) func aSweptTubeIsASolidWithRoundEnds(bend: Float) async throws {
        let stage = try Stage()
        let tube = SurfaceTube(start: SIMD4(0, 0, 0, 0.5), startHandle: SIMD4(0.5, bend, 0, 0.5), endHandle: SIMD4(1.5, bend, 0, 0.5), end: SIMD4(2, 0, 0, 0.5))
        let mesh = try await SurfaceMesh(tubes: [tube, tube], sides: 32, on: stage.device)
        #expect(mesh.isClosed)
        #expect(mesh.parts.count == 2)
        #expect(abs(mesh.bounds.minimum.x + 0.5) < 0.01 + Double(bend) / 4)
        #expect(abs(mesh.bounds.maximum.x - 2.5) < 0.01 + Double(bend) / 4)
        let hit = try #require(try await stage.hits([ModelObject(id: 1, mesh: mesh)], at: 1, 0.2 + 0.75 * Double(bend)).first)
        #expect(hit.normal.z > 0.8)
        #expect(hit.part == 0)
    }

    // --- [LIGHT]

    @Test(arguments: [[true], [false], [true, false], [false, false]]) func aStudyAsksForFramesUntilEverySunIsSpentInEachView(areWide: [Bool]) async throws {
        let stage = try Stage()
        let floor = try await stage.boxes([SIMD3(-3.5, -3.5, -1)], size: SIMD3(7, 7, 1))
        let above = try #require(CameraPose(eye: SIMD3(0, 0, 3), target: .zero, up: SIMD3(0, 1, 0), lens: .fisheye(height: .pi)))
        let poses = try areWide.map { isWide in try isWide ? above : stage.pose() }
        let study = try await stage.settled(ModelScene([ModelObject(id: 1, mesh: floor)]), as: ModelStyle(surface: hours(of: 20)), from: poses)
        #expect(study.frames == 3)
        #expect(simd_distance(try stage.color(study.picture, at: 0.06, 0.06), SIMD3(0, 0, 1)) < 0.01)
    }

    @Test(arguments: [(true, SIMD3(1, 0, 0)), (false, SIMD3(0, 0, 1))] as [(Bool, SIMD3<Float>)]) func whatIsSeenThroughStillCastsItsShadeWhereItIsBuilt(
        castsShade: Bool, color: SIMD3<Float>
    ) async throws {
        let stage = try Stage()
        let (floor, roof) = (try await stage.boxes([SIMD3(-3.5, -3.5, -1)], size: SIMD3(7, 7, 1)), try await stage.boxes([SIMD3(0, 0, 2)]))
        let layer = SurfaceLayers(objects: [2], castsShade: castsShade, tint: SIMD4(1, 1, 1, 0))
        let first = ModelScene([ModelObject(id: 1, mesh: floor), ModelObject(id: 2, mesh: roof)])
        var moved = first
        moved.objects[id: 2]?.transform = .moved(-2, 0, 0)
        let pictures = try await stage.pictures(of: [first, moved], as: ModelStyle(surface: hours(of: 1), layers: [layer]))
        let lit = SIMD3<Float>(0, 0, 1)
        let (under, beside) = try (pictures.map { picture in try stage.color(picture, at: 0.56) }, pictures.map { picture in try stage.color(picture, at: -1.44) })
        #expect(zip(under + beside, [color, lit, lit, color]).allSatisfy { shown, expected in simd_distance(shown, expected) < 0.01 })
    }

    @Test(arguments: [(0.56, SIMD3(1, 0, 0)), (-1.44, SIMD3(0, 0, 1)), (2.56, SIMD3(0, 1, 0))] as [(Double, SIMD3<Float>)]) func aCutKeepsTheShadeOfWhatItRemovesAndHoldsNoLightItself(
        x: Double, color: SIMD3<Float>
    ) async throws {
        let stage = try Stage()
        let (floor, wall) = (try await stage.boxes([SIMD3(-3.5, -3.5, -1)], size: SIMD3(7, 7, 1)), try await stage.boxes([.zero]))
        let scene = ModelScene([ModelObject(id: 1, mesh: floor), ModelObject(id: 2, mesh: wall, transform: .moved(0, 0, 2)), ModelObject(id: 3, mesh: wall, transform: .moved(2, 0, 0))])
        let section = ModelSection([try .facing(SIMD3(0, 0, 1), through: SIMD3(0, 0, 0.5))])
        let picture = try #require(try await stage.pictures(of: [scene], as: ModelStyle(surface: hours(of: 1), section: section)).first)
        #expect(simd_distance(try stage.color(picture, at: x), color) < 0.01)
    }
}
