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

private func rectangle(x: Float, y: Float, width: Float, height: Float) -> [VectorSegment] {
    let corners = [SIMD2(x, y), SIMD2(x + width, y), SIMD2(x + width, y + height), SIMD2(x, y + height)]
    return zip(corners, corners.dropFirst() + [corners[0]]).map { start, end in .line(start, end) }
}

private func tile(x: Float, y: Float, width: Float, height: Float, _ color: SIMD4<Float>, id: UInt32 = 0) -> VectorNode {
    .fill(VectorPath(rectangle(x: x, y: y, width: width, height: height)), with: VectorPaint(color), id: id)
}

private func filling(_ nodes: [VectorNode], width: Int, height: Int) throws(RenderingError) -> VectorScene {
    VectorScene(try VectorDrawing(nodes), view: VectorView(extent: SIMD2(UInt32(width), UInt32(height))))
}

private func drawn(_ nodes: [VectorNode], width: Int, height: Int) async throws -> [Raster<SIMD4<Float16>>] {
    let device = try GPU.current.device
    let scene = try filling(nodes, width: width, height: height)
    let written = try device.output(.rgba16, width, height, usage: [.shaderRead, .shaderWrite])
    let blended = try device.output(.rgba16, width, height, usage: [.shaderRead, .renderTarget])
    _ = try await Renderer.shared(for: device).run([.vector(scene, into: written), .vector(scene, into: blended)])
    return try [written, blended].map { target in try target.raster(.rgba16) }
}

private func repainted(_ first: [VectorNode], as second: [VectorNode], in view: VectorView) async throws -> (crop: VectorView, pages: [Raster<SIMD4<Float16>>]) {
    let device = try GPU.current.device
    let before = try VectorDrawing(first)
    let after = try VectorDrawing(second, after: before)
    let crop = try #require(try view.showing(after.changed))
    let pages = try (0..<2).map { _ in try device.output(.rgba16, Int(view.extent.x), Int(view.extent.y), usage: [.shaderRead, .shaderWrite]) }
    let draws = [(before, view, pages[0]), (after, crop, pages[0]), (after, view, pages[1])]
    _ = try await Renderer.shared(for: device).run(draws.map { drawing, view, page in .vector(VectorScene(drawing, view: view), into: page) })
    return (crop, try pages.map { page in try page.raster(.rgba16) })
}

private func queried() async throws -> (scene: VectorScene.Prepared, ring: FrameRing) {
    let ring = try FrameRing(device: GPU.current.device)
    let nodes = [tile(x: 0, y: 0, width: 20, height: 16, .one, id: 1), tile(x: 10, y: 2, width: 12, height: 12, .one, id: 2), tile(x: 8, y: 4, width: 8, height: 8, .one, id: 3)]
    let library = try PipelineLibrary(device: ring.device, bundle: VectorScene.shaders)
    return (try await filling(nodes, width: 64, height: 16).prepared(on: ring, using: library), ring)
}

private func expect(_ pages: [Raster<SIMD4<Float16>>], show expected: Raster<SIMD4<Float16>>, within tolerance: Float16 = 0.002, sourceLocation: SourceLocation = #Testing::sourceLocation) throws {
    try #require(!pages.isEmpty, sourceLocation: sourceLocation)
    try pages.forEach { page in try page.expect(matches: expected, within: tolerance, sourceLocation: sourceLocation) }
}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.gpu, .serialized) struct VectorSceneTests {

    // --- [DRAWING]

    @Test func aSceneIsPreparedOnceAndAnyRingDrawsIt() async throws {
        let device = try GPU.current.device
        let library = try PipelineLibrary(device: device, bundle: VectorScene.shaders)
        let (ring, other) = (try FrameRing(device: device), try FrameRing(device: device))
        let scene = try filling([.fill(VectorPath(rectangle(x: 8, y: 4, width: 12, height: 20)), with: VectorPaint(SIMD4(1, 0, 0, 1)))], width: 32, height: 28)
        let first = try await scene.prepared(on: ring, using: library)
        let cancelled = Task {
            Task.cancelCurrent()
            return try await scene.prepared(on: ring, using: library)
        }
        await #expect(throws: RenderingError.cancelled) { try await cancelled.value }
        let second = try await scene.prepared(on: other, using: library)
        let segments = try #require(first.kept[.segments]?.buffer)
        #expect(second.kept[.segments]?.buffer === segments)
        let target = try device.output(.rgba16, 32, 28, usage: [.shaderRead, .shaderWrite])
        _ = try await other.submit { graph throws(RenderingError) in try graph.encode(second.passes(into: [.color: target])) }.completion()
        let expected = Raster<SIMD4<Float16>>(width: 32, height: 28) { x, y in (8..<20).contains(x) && (4..<24).contains(y) ? SIMD4(1, 0, 0, 1) : .zero }
        try target.raster(.rgba16).expect(matches: expected, within: 0.002)
    }

    @Test func aDashedStrokeFarFromTheOriginShowsItsImageOnBothRoutes() async throws {
        let device = try GPU.current.device
        let origin = CGFloat(1 << 25)
        let line = CGMutablePath()
        line.move(to: CGPoint(x: origin, y: origin))
        line.addLine(to: CGPoint(x: origin + 24, y: origin))
        let style = VectorStrokeStyle(start: .butt, end: .butt, dashes: [4, 4], dashPhase: 2)
        let image = try device.texture(.rgba32, 24, 8) { x, _ in SIMD4<Float>(Float(x) / 8, 0, 0, 0.5) }
        let path = VectorPath(line, transform: .init(translationX: -origin, y: 4 - origin))
        let expected = Raster<SIMD4<Float16>>(width: 24, height: 8) { x, y in (2..<6).contains(y) && (x + 2) % 8 < 4 ? SIMD4(Float16(x) / 8, 0, 0, 0.5) : .zero }
        let routes = try await drawn([.stroke(path, with: VectorPaint(image: image), width: 4, style: style)], width: 24, height: 8)
        try expect(routes, show: expected)
    }

    @Test func aPictureIsNotPaintedIntoItself() async throws {
        let device = try GPU.current.device
        let picture = try device.output(.rgba8, 24, 8)
        let scene = try filling([.fill(VectorPath(rectangle(x: 5, y: 2, width: 11, height: 4)), with: VectorPaint(image: picture))], width: 24, height: 8)
        await #expect(throws: RenderingError.unmet(.disjointStorage)) { try await Renderer.shared(for: device).run([.vector(scene, into: picture)]) }
    }

    @Test func nestedClipsAnEvenOddHoleAndABlendModeCompositeAlikeOnBothRoutes() async throws {
        func clipped(to outline: [VectorSegment], _ inside: VectorNode) -> VectorNode { VectorNode(.group(VectorGroup(clip: VectorPath(outline)), [inside]), opacity: 0.5) }
        let holed = VectorPath(rectangle(x: 4, y: 3, width: 29, height: 21) + rectangle(x: 12, y: 8, width: 9, height: 8))
        let layer = VectorNode.fill(holed, with: VectorPaint(SIMD4(0.25, 0.8, 0.5, 1)), rule: .even_odd, blendMode: .multiply)
        let nodes: [VectorNode] = [
            .fill(VectorPath(rectangle(x: 2, y: 2, width: 33, height: 23)), with: VectorPaint(SIMD4(0.8, 0.5, 0.25, 1))),
            clipped(to: rectangle(x: 6, y: 4, width: 23, height: 18), clipped(to: rectangle(x: 9, y: 6, width: 18, height: 14), layer))
        ]
        let expected = Raster<SIMD4<Float16>>(width: 43, height: 29) { x, y in
            let covered = (2..<35).contains(x) && (2..<25).contains(y)
            let multiplied = (9..<27).contains(x) && (6..<20).contains(y) && !((12..<21).contains(x) && (8..<16).contains(y))
            return covered ? multiplied ? SIMD4(0.65, 0.475, 0.21875, 1) : SIMD4(0.8, 0.5, 0.25, 1) : .zero
        }
        let routes = try await drawn(nodes, width: 43, height: 29)
        try expect(routes, show: expected, within: 0.004)
    }

    // --- [VIEWS]

    @Test func eachViewShowsTheNodesItNamesAtItsOwnPlace() async throws {
        let device = try GPU.current.device
        let (red, green, blue) = (SIMD4<Float>(1, 0, 0, 1), SIMD4<Float>(0, 1, 0, 1), SIMD4<Float>(0, 0, 1, 1))
        let drawing = try VectorDrawing([tile(x: 2, y: 2, width: 12, height: 12, red, id: 1), tile(x: 2, y: 2, width: 12, height: 12, green, id: 2)])
        let extent = SIMD2<UInt32>(16, 16)
        let views = [
            VectorView(extent: extent, place: SIMD2(16, 0), nodes: drawing.nodes(identifiedBy: 1)), VectorView(extent: extent, nodes: drawing.nodes(identifiedBy: 2)),
            VectorView(extent: extent, background: blue, place: SIMD2(32, 0), nodes: 0..<0)
        ]
        let sheet = try device.output(.rgba16, 48, 16, usage: [.shaderRead, .shaderWrite])
        _ = try await Renderer.shared(for: device).run([.vector(VectorScene(drawing, views: views), into: sheet)])
        let shown = [green, red].map { color in SIMD4<Float16>(color) }
        try expect([sheet.raster(.rgba16)], show: Raster(width: 48, height: 16) { x, y in x >= 32 ? SIMD4<Float16>(blue) : (2..<14).contains(x % 16) && (2..<14).contains(y) ? shown[x / 16] : .zero })
    }

    @Test func aSceneWithoutAViewIsRefused() async throws {
        let ring = try FrameRing(device: GPU.current.device)
        let scene = VectorScene(try VectorDrawing([tile(x: 0, y: 0, width: 4, height: 4, .one)]), views: [])
        let refusal = try await #require(throws: RenderingError.self) { try await scene.prepared(on: ring, using: PipelineLibrary(device: ring.device, bundle: VectorScene.shaders)) }.refusal
        #expect(refusal?.place == "view_count")
    }

    // --- [CHANGES]

    @Test func aShapeThatMovesUncoversWhatItStoodOnAndNothingBeyond() async throws {
        let (green, red) = (tile(x: 0, y: 0, width: 20, height: 16, SIMD4(0, 1, 0, 1)), SIMD4<Float>(1, 0, 0, 1))
        let (crop, pages) = try await repainted([green, tile(x: 8, y: 4, width: 8, height: 8, red)], as: [green, tile(x: 12, y: 4, width: 8, height: 8, red)], in: VectorView(extent: SIMD2(64, 16)))
        #expect(crop.extent.x < 20)
        try expect(pages, show: Raster(width: 64, height: 16) { x, y in x >= 20 ? .zero : x >= 12 && (4..<12).contains(y) ? SIMD4(1, 0, 0, 1) : SIMD4(0, 1, 0, 1) })
    }

    @Test(arguments: [(0, 0x1p24, 8), (-1, -0x1p24, -8)] as [(Float, Float, Float)]) func aShapeWhoseFarEdgeNoFloatHoldsIsRepaintedToThatEdge(left: Float, shift: Float, scale: Float) async throws {
        func placed(_ color: SIMD4<Float>) -> VectorNode {
            var node = tile(x: left, y: 0, width: 1, height: 1, color)
            node.transform = packed_float3x2(rows: (SIMD2(1, 0), SIMD2(0, 1), SIMD2(shift, 0)))
            return node
        }
        let view = VectorView(extent: SIMD2(16, 16), transform: simd_float3x3(columns: (SIMD3(scale, 0, 0), SIMD3(0, 8, 0), SIMD3(-0x1p27, 0, 1))))
        let (_, pages) = try await repainted([placed(SIMD4(1, 0, 0, 1))], as: [placed(SIMD4(0, 1, 0, 1))], in: view)
        try expect(pages, show: Raster(width: 16, height: 16) { x, y in x < 8 && y < 8 ? SIMD4(0, 1, 0, 1) : .zero })
    }

    @Test func aMaskTurnedInsideOutRepaintsWhatLiesFarFromIt() async throws {
        let color = SIMD4<Float>(0.25, 0.5, 0.75, 1)
        func masked(_ isInverted: Bool) -> [VectorNode] {
            let mask = VectorGroup.Mask([tile(x: 0, y: 0, width: 4, height: 4, .one)], isInverted: isInverted)
            return [VectorNode(.group(VectorGroup(mask: mask), [tile(x: 0, y: 0, width: 32, height: 32, color)]))]
        }
        let (_, pages) = try await repainted(masked(false), as: masked(true), in: VectorView(extent: SIMD2(32, 32)))
        try expect(pages, show: Raster(width: 32, height: 32) { x, y in x < 4 && y < 4 ? .zero : SIMD4(color) })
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
