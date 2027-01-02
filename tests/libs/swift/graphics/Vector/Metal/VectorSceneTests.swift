internal import CoreGraphics
internal import CustomDump
internal import Fixtures
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import TestSupport
internal import Testing
internal import VectorLayout
internal import simd

@testable internal import Vector

// --- [FIXTURES] ------------------------------------------------------------------------

func polygon(_ corners: [SIMD2<Float>]) -> [VectorSegment] { zip(corners, corners.dropFirst() + corners.prefix(1)).map { start, end in .line(start, end) } }

private func rectangle(x: Float, y: Float, width: Float, height: Float) -> [VectorSegment] { polygon([SIMD2(x, y), SIMD2(x + width, y), SIMD2(x + width, y + height), SIMD2(x, y + height)]) }

private func tile(x: Float, y: Float, width: Float, height: Float, _ color: SIMD4<Float>, id: UInt32 = 0) -> VectorNode {
    .fill(VectorPath(rectangle(x: x, y: y, width: width, height: height)), with: VectorPaint(color), id: id)
}

private func filling(_ nodes: [VectorNode], width: Int, height: Int) throws(RenderingError) -> VectorScene {
    VectorScene(try VectorDrawing(nodes), view: VectorView(extent: SIMD2(UInt32(width), UInt32(height))))
}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.gpu, .serialized) struct VectorSceneTests {
    private let device: any MTLDevice

    init() throws { device = try GPU.current.device }

    private func expectDrawing(
        _ nodes: [VectorNode], toMatch expected: Raster<SIMD4<Float16>>, within tolerance: Float16 = 0.002, sourceLocation: SourceLocation = #Testing::sourceLocation
    ) async throws {
        let scene = try filling(nodes, width: expected.width, height: expected.height)
        let outputs = try [MTLTextureUsage.shaderWrite, .renderTarget].map { usage in try device.output(.rgba16, expected.width, expected.height, usage: [.shaderRead, usage]) }
        _ = try await Renderer.shared(for: device).run(outputs.map { .vector(scene, into: $0) })
        try outputs.forEach { target in try target.raster(.rgba16).expect(matches: expected, within: tolerance, "Texture usage \(target.usage)", sourceLocation: sourceLocation) }
    }

    private func expectRepaint(
        _ first: [VectorNode], as second: [VectorNode], toMatch expected: Raster<SIMD4<Float16>>, transform: simd_float3x3 = matrix_identity_float3x3,
        sourceLocation: SourceLocation = #Testing::sourceLocation
    ) async throws -> VectorView {
        let before = try VectorDrawing(first)
        let after = try VectorDrawing(second, after: before)
        let view = VectorView(extent: SIMD2(UInt32(expected.width), UInt32(expected.height)), transform: transform)
        let crop = try #require(try view.showing(after.changed), sourceLocation: sourceLocation)
        func page() throws -> any MTLTexture { try device.output(.rgba16, expected.width, expected.height, usage: [.shaderRead, .shaderWrite]) }
        let (edited, full) = (try page(), try page())
        let draws = [(before, view, edited), (after, crop, edited), (after, view, full)]
        _ = try await Renderer.shared(for: device).run(draws.map { drawing, view, page in .vector(VectorScene(drawing, view: view), into: page) })
        try edited.raster(.rgba16).expect(matches: expected, within: 0.002, "Repaint", sourceLocation: sourceLocation)
        try full.raster(.rgba16).expect(matches: expected, within: 0.002, "Full draw", sourceLocation: sourceLocation)
        return crop
    }

    private func queried() async throws -> (scene: VectorScene.Prepared, ring: FrameRing) {
        let ring = try FrameRing(device: device)
        let nodes = [tile(x: 0, y: 0, width: 20, height: 16, .one, id: 1), tile(x: 10, y: 2, width: 12, height: 12, .one, id: 2), tile(x: 8, y: 4, width: 8, height: 8, .one, id: 3)]
        let library = try PipelineLibrary(device: ring.device, bundle: VectorScene.shaders)
        return (try await filling(nodes, width: 64, height: 16).prepared(on: ring, using: library), ring)
    }

    // --- [DRAWING]

    @Test func aSceneIsPreparedOnceAndAnyRingDrawsIt() async throws {
        let library = try PipelineLibrary(device: device, bundle: VectorScene.shaders)
        let (ring, other) = (try FrameRing(device: device), try FrameRing(device: device))
        let expected = Raster<SIMD4<Float16>>(width: 32, height: 28) { x, y in (8..<20).contains(x) && (4..<24).contains(y) ? SIMD4(1, 0, 0, 1) : .zero }
        let scene = try filling([tile(x: 8, y: 4, width: 12, height: 20, SIMD4(1, 0, 0, 1))], width: expected.width, height: expected.height)
        let executor = ManualExecutor()
        let cancelled = Task(executorPreference: executor) { try await scene.prepared(on: ring, using: library) }
        let survivor = Task(executorPreference: executor) { try await scene.prepared(on: other, using: library) }
        executor.runUntilIdle(limit: 2)
        cancelled.cancel()
        executor.release()
        let first = try await survivor.value
        await #expect(throws: RenderingError.cancelled) { try await cancelled.value }
        let second = try await scene.prepared(on: ring, using: library)
        let segments = try #require(first.kept[.segments]?.buffer)
        #expect(second.kept[.segments]?.buffer === segments)
        let target = try device.output(.rgba16, expected.width, expected.height, usage: [.shaderRead, .shaderWrite])
        _ = try await other.submit { graph throws(RenderingError) in try graph.encode(second.passes(into: [.color: target])) }.completion()
        try target.raster(.rgba16).expect(matches: expected, within: 0.002)
    }

    @Test func aDashedStrokeFarFromTheOriginShowsItsImageOnBothRoutes() async throws {
        let origin = CGFloat(1 << 25)
        let line = CGMutablePath()
        line.move(to: CGPoint(x: origin, y: origin))
        line.addLine(to: CGPoint(x: origin + 24, y: origin))
        let style = VectorStrokeStyle(start: .butt, end: .butt, dashes: [4, 4], dashPhase: 2)
        let image = try device.texture(.rgba32, 24, 8) { x, _ in SIMD4<Float>(Float(x) / 8, 0, 0, 0.5) }
        let path = VectorPath(line, transform: .init(translationX: -origin, y: 4 - origin))
        let expected = Raster<SIMD4<Float16>>(width: image.width, height: image.height) { x, y in (2..<6).contains(y) && (x + 2) % 8 < 4 ? SIMD4(Float16(x) / 8, 0, 0, 0.5) : .zero }
        try await expectDrawing([.stroke(path, with: VectorPaint(image: image), width: 4, style: style)], toMatch: expected)
    }

    @Test func aPictureIsNotPaintedIntoItself() async throws {
        let picture = try device.output(.rgba8, 24, 8)
        let scene = try filling([.fill(VectorPath(rectangle(x: 5, y: 2, width: 11, height: 4)), with: VectorPaint(image: picture))], width: picture.width, height: picture.height)
        await #expect(throws: RenderingError.unmet(.disjointStorage)) { try await Renderer.shared(for: device).run([.vector(scene, into: picture)]) }
    }

    @Test func nestedClipsAnEvenOddHoleAndABlendModeCompositeAlikeOnBothRoutes() async throws {
        func clipped(to outline: [VectorSegment], _ inside: VectorNode) -> VectorNode { VectorNode(.group(VectorGroup(clip: VectorPath(outline)), [inside]), opacity: 0.5) }
        let holed = VectorPath(rectangle(x: 4, y: 3, width: 29, height: 21) + rectangle(x: 12, y: 8, width: 9, height: 8))
        let layer = VectorNode.fill(holed, with: VectorPaint(SIMD4(0.25, 0.8, 0.5, 1)), rule: .even_odd, blendMode: .multiply)
        let nodes: [VectorNode] = [
            tile(x: 2, y: 2, width: 33, height: 23, SIMD4(0.8, 0.5, 0.25, 1)),
            clipped(to: rectangle(x: 6, y: 4, width: 23, height: 18), clipped(to: rectangle(x: 9, y: 6, width: 18, height: 14), layer))
        ]
        let expected = Raster<SIMD4<Float16>>(width: 43, height: 29) { x, y in
            let covered = (2..<35).contains(x) && (2..<25).contains(y)
            let multiplied = (9..<27).contains(x) && (6..<20).contains(y) && !((12..<21).contains(x) && (8..<16).contains(y))
            return covered ? multiplied ? SIMD4(0.65, 0.475, 0.21875, 1) : SIMD4(0.8, 0.5, 0.25, 1) : .zero
        }
        try await expectDrawing(nodes, toMatch: expected, within: 0.004)
    }

    // --- [VIEWS]

    @Test func eachViewShowsTheNodesItNamesAtItsOwnPlace() async throws {
        let (red, green, blue) = (SIMD4<Float>(1, 0, 0, 1), SIMD4<Float>(0, 1, 0, 1), SIMD4<Float>(0, 0, 1, 1))
        let drawing = try VectorDrawing([tile(x: 2, y: 2, width: 12, height: 12, red, id: 1), tile(x: 2, y: 2, width: 12, height: 12, green, id: 2)])
        let extent = SIMD2<UInt32>(16, 16)
        let views = [
            VectorView(extent: extent, place: SIMD2(16, 0), nodes: drawing.nodes(identifiedBy: 1)), VectorView(extent: extent, nodes: drawing.nodes(identifiedBy: 2)),
            VectorView(extent: extent, background: blue, place: SIMD2(32, 0), nodes: 0..<0)
        ]
        let sheet = try device.output(.rgba16, Int(extent.x) * views.count, Int(extent.y), usage: [.shaderRead, .shaderWrite])
        _ = try await Renderer.shared(for: device).run([.vector(VectorScene(drawing, views: views), into: sheet)])
        let shown = [green, red].map { color in SIMD4<Float16>(color) }
        let expected = Raster<SIMD4<Float16>>(width: sheet.width, height: sheet.height) { x, y in
            let (view, column) = x.quotientAndRemainder(dividingBy: Int(extent.x))
            return view == shown.count ? SIMD4(blue) : (2..<14).contains(column) && (2..<14).contains(y) ? shown[view] : .zero
        }
        try sheet.raster(.rgba16).expect(matches: expected, within: 0.002)
    }

    @Test func aSceneWithoutAViewIsRefused() async throws {
        let ring = try FrameRing(device: device)
        let scene = VectorScene(try VectorDrawing([tile(x: 0, y: 0, width: 4, height: 4, .one)]), views: [])
        let refusal = try await #require(throws: RenderingError.self) { try await scene.prepared(on: ring, using: PipelineLibrary(device: ring.device, bundle: VectorScene.shaders)) }.refusal
        #expect(refusal?.place == "view_count")
    }

    // --- [CHANGES]

    @Test func aShapeThatMovesUncoversWhatItStoodOnAndNothingBeyond() async throws {
        let (green, red) = (tile(x: 0, y: 0, width: 20, height: 16, SIMD4(0, 1, 0, 1)), SIMD4<Float>(1, 0, 0, 1))
        let expected = Raster<SIMD4<Float16>>(width: 64, height: 16) { x, y in x >= 20 ? .zero : x >= 12 && (4..<12).contains(y) ? SIMD4(1, 0, 0, 1) : SIMD4(0, 1, 0, 1) }
        let crop = try await expectRepaint([green, tile(x: 8, y: 4, width: 8, height: 8, red)], as: [green, tile(x: 12, y: 4, width: 8, height: 8, red)], toMatch: expected)
        #expect(crop.extent.x < 20)
    }

    @Test(arguments: [(0, 0x1p24, 8), (-1, -0x1p24, -8)] as [(Float, Float, Float)]) func aShapeWhoseFarEdgeNoFloatHoldsIsRepaintedToThatEdge(left: Float, shift: Float, scale: Float) async throws {
        func placed(_ color: SIMD4<Float>) -> VectorNode {
            var node = tile(x: left, y: 0, width: 1, height: 1, color)
            node.transform = packed_float3x2(rows: (SIMD2(1, 0), SIMD2(0, 1), SIMD2(shift, 0)))
            return node
        }
        let transform = simd_float3x3(columns: (SIMD3(scale, 0, 0), SIMD3(0, 8, 0), SIMD3(-shift * scale, 0, 1)))
        let expected = Raster<SIMD4<Float16>>(width: 16, height: 16) { x, y in x < 8 && y < 8 ? SIMD4(0, 1, 0, 1) : .zero }
        _ = try await expectRepaint([placed(SIMD4(1, 0, 0, 1))], as: [placed(SIMD4(0, 1, 0, 1))], toMatch: expected, transform: transform)
    }

    @Test func aMaskTurnedInsideOutRepaintsWhatLiesFarFromIt() async throws {
        let color = SIMD4<Float>(0.25, 0.5, 0.75, 1)
        func masked(_ isInverted: Bool) -> [VectorNode] {
            let mask = VectorGroup.Mask([tile(x: 0, y: 0, width: 4, height: 4, .one)], isInverted: isInverted)
            return [VectorNode(.group(VectorGroup(mask: mask), [tile(x: 0, y: 0, width: 32, height: 32, color)]))]
        }
        let expected = Raster<SIMD4<Float16>>(width: 32, height: 32) { x, y in x < 4 && y < 4 ? .zero : SIMD4(color) }
        _ = try await expectRepaint(masked(false), as: masked(true), toMatch: expected)
    }

    // --- [QUERIES]

    @Test(arguments: [(1, [[], [1], [3]]), (2, [[], [1], [3, 2]]), (4, [[], [1], [3, 2, 1]])] as [(Int, [[UInt32]])]) func eachPointFindsTheNodesOverItFrontFirst(
        most: Int, names: [[UInt32]]
    ) async throws {
        let (scene, ring) = try await queried()
        let hits = try await scene.hits(at: [SIMD2(40, 8), SIMD2(4, 8), SIMD2(12, 8)], upTo: most, on: ring)
        expectNoDifference(hits.map { hits in hits.map(\.id) }, names)
        let none = try await scene.hits(at: [], upTo: most, on: ring)
        #expect(none.isEmpty)
    }

    @Test(
        arguments: [
            (0, -1, 0, "query.hit_count"), (0, 0, 0, "query.hit_count"), (0, Int(vector_hit_limit) + 1, 0, "query.hit_count"), (0, Int(UInt32.max) + 1, 0, "query.hit_count"),
            (0, .max, 0, "query.hit_count"), (-1, 1, 0, "query.reach"), (Float(vector_reach_limit).nextUp, 1, 0, "query.reach"), (0, 1, -1, "query.view"), (0, 1, 1, "query.view")
        ] as [(Float, Int, Int, String)]) func aQueryPastItsLimitsIsRefusedAtTheControlThatPassesThem(reach: Float, most: Int, view: Int, place: String) async throws
    {
        let (scene, ring) = try await queried()
        let refusal = try await #require(throws: RenderingError.self) { try await scene.hits(at: [SIMD2(4, 8)], within: reach, upTo: most, in: view, on: ring) }.refusal
        #expect(refusal?.place == place)
    }

    @Test func aQueryThatCannotFitItsHitsIsRefusedBeforeAllocation() async throws {
        let (scene, ring) = try await queried()
        let limit = ring.device.maxBufferLength
        let stride = MemoryLayout<vector_hit>.stride * Int(vector_hit_limit)
        let points = [SIMD2<Float>](repeating: .zero, count: limit / stride + 1)
        await #expect(throws: RenderingError.unmet(.capacity(points.count * stride, limit: limit))) { try await scene.hits(at: points, upTo: Int(vector_hit_limit), on: ring) }
    }

    @Test func aPointThatIsNoNumberFindsNothingAndIsRefused() async throws {
        let (scene, ring) = try await queried()
        await #expect(throws: RenderingError.unmet(.parameters)) { try await scene.hits(at: [SIMD2(4, 8), SIMD2(.nan, 8)], on: ring) }
    }
}
