internal import CoreGraphics
internal import CustomDump
internal import Fixtures
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import TestSupport
internal import Testing
internal import VectorLayout

@testable internal import Vector

// --- [FIXTURES] ------------------------------------------------------------------------

private func rectangle(x: Float, y: Float, width: Float, height: Float) -> [VectorSegment] {
    let corners = [SIMD2(x, y), SIMD2(x + width, y), SIMD2(x + width, y + height), SIMD2(x, y + height)]
    return zip(corners, corners.dropFirst() + [corners[0]]).map { start, end in .line(start, end) }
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

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.gpu, .serialized) struct VectorSceneTests {
    @Test func aSceneIsPreparedOnceAndAnyRingDrawsIt() async throws {
        let device = try GPU.current.device
        let library = try PipelineLibrary(device: device, bundle: VectorScene.shaders)
        let (ring, other) = (try FrameRing(device: device), try FrameRing(device: device))
        let scene = try filling([.fill(VectorPath(rectangle(x: 8, y: 4, width: 12, height: 20)), with: VectorPaint(SIMD4(1, 0, 0, 1)))], width: 32, height: 28)
        let first = try await scene.prepared(on: ring, using: library)
        let second = try await scene.prepared(on: other, using: library)
        let segments = try #require(first.tables.kept[.segments]?.buffer)
        #expect(second.tables.kept[.segments]?.buffer === segments)
        let target = try device.output(.rgba16, 32, 28, usage: [.shaderRead, .shaderWrite])
        _ = try await other.submit { graph throws(RenderingError) in try graph.encode(second.passes(into: [.color: target])) }.completion()
        let expected = Raster<SIMD4<Float16>>(width: 32, height: 28) { x, y in (8..<20).contains(x) && (4..<24).contains(y) ? SIMD4(1, 0, 0, 1) : .zero }
        expectNoDifference(try target.raster(.rgba16).snapped(to: expected, within: 0.002), expected)
    }

    @Test func eachViewDrawsItsOwnNodesAtItsPlace() async throws {
        let device = try GPU.current.device
        let inks = [SIMD4<Float>(1, 0, 0, 1), SIMD4<Float>(0, 1, 0, 1)]
        let square = VectorPath(rectangle(x: 2, y: 2, width: 12, height: 12))
        let drawing = try VectorDrawing(inks.enumerated().map { index, ink in .fill(square, with: VectorPaint(ink), id: UInt32(index + 1)) })
        let views = [1, 2].map { id in VectorView(extent: SIMD2(16, 16), place: SIMD2(16 * (2 - id), 0), nodes: drawing.nodes(identifiedBy: id)) }
        let target = try device.output(.rgba16, 32, 16, usage: [.shaderRead, .shaderWrite])
        _ = try await Renderer.shared(for: device).run([.vector(VectorScene(drawing, views: views), into: target)])
        let expected = Raster<SIMD4<Float16>>(width: 32, height: 16) { x, y in
            let covered = (2..<14).contains(x % 16) && (2..<14).contains(y)
            return covered ? x < 16 ? SIMD4(0, 1, 0, 1) : SIMD4(1, 0, 0, 1) : .zero
        }
        expectNoDifference(try target.raster(.rgba16).snapped(to: expected, within: 0.002), expected)
    }

    @Test func aClickNamesTheNodesUnderItAndAMoveDrawsItsPlaceAlone() async throws {
        let device = try GPU.current.device
        let library = try PipelineLibrary(device: device, bundle: VectorScene.shaders)
        let ring = try FrameRing(device: device)
        func nodes(at x: Float) -> [VectorNode] {
            [
                .fill(VectorPath(rectangle(x: 0, y: 0, width: 20, height: 16)), with: VectorPaint(SIMD4(0, 1, 0, 1)), id: 1),
                .fill(VectorPath(rectangle(x: x, y: 4, width: 8, height: 8)), with: VectorPaint(SIMD4(1, 0, 0, 1)), id: 2)
            ]
        }
        let view = VectorView(extent: SIMD2(64, 16))
        let before = try VectorDrawing(nodes(at: 8))
        let found = try await VectorScene(before, view: view).prepared(on: ring, using: library).hits(at: [SIMD2(12, 8), SIMD2(4, 8), SIMD2(40, 8)], upTo: 2, on: ring)
        #expect(found.map { hits in hits.map(\.id) } == [[2, 1], [1], []])
        let after = try VectorDrawing(nodes(at: 12), after: before)
        let part = try #require(view.showing(after.changed))
        #expect(part.extent.x < 20)
        let target = try device.output(.rgba16, 64, 16, usage: [.shaderRead, .shaderWrite])
        _ = try await Renderer.shared(for: device).run([.vector(VectorScene(before, view: view), into: target), .vector(VectorScene(after, view: part), into: target)])
        let expected = Raster<SIMD4<Float16>>(width: 64, height: 16) { x, y in x >= 20 ? .zero : (12..<20).contains(x) && (4..<12).contains(y) ? SIMD4(1, 0, 0, 1) : SIMD4(0, 1, 0, 1) }
        expectNoDifference(try target.raster(.rgba16).snapped(to: expected, within: 0.002), expected)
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
        let routes = try await drawn([.stroke(path, with: VectorPaint(image: image), width: 4, style: style)], width: 24, height: 8).map { $0.snapped(to: expected, within: 0.002) }
        expectNoDifference(routes, [expected, expected])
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
        let layer = VectorNode.fill(holed, with: VectorPaint(SIMD4(0.25, 0.8, 0.5, 1)), rule: .evenodd, blendMode: .blending_mode_code_multiply)
        let nodes: [VectorNode] = [
            .fill(VectorPath(rectangle(x: 2, y: 2, width: 33, height: 23)), with: VectorPaint(SIMD4(0.8, 0.5, 0.25, 1))),
            clipped(to: rectangle(x: 6, y: 4, width: 23, height: 18), clipped(to: rectangle(x: 9, y: 6, width: 18, height: 14), layer))
        ]
        let expected = Raster<SIMD4<Float16>>(width: 43, height: 29) { x, y in
            let covered = (2..<35).contains(x) && (2..<25).contains(y)
            let multiplied = (9..<27).contains(x) && (6..<20).contains(y) && !((12..<21).contains(x) && (8..<16).contains(y))
            return covered ? multiplied ? SIMD4(0.65, 0.475, 0.21875, 1) : SIMD4(0.8, 0.5, 0.25, 1) : .zero
        }
        let routes = try await drawn(nodes, width: 43, height: 29).map { $0.snapped(to: expected, within: 0.004) }
        expectNoDifference(routes, [expected, expected])
    }
}
