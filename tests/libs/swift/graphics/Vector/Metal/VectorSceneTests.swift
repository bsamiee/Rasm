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

private func drawn(_ scene: VectorScene, width: Int, height: Int) async throws -> [Raster<SIMD4<Float16>>] {
    let device = try GPU.current.device
    let computed = try device.output(.rgba16, width, height, usage: [.shaderRead, .shaderWrite])
    let rasterized = try device.output(.rgba16, width, height, usage: [.shaderRead, .renderTarget])
    try #require(!scene.prefersRaster(computed) && scene.prefersRaster(rasterized))
    _ = try await Renderer.shared(for: device).run([.vector(scene, into: computed), .vector(scene, into: rasterized)])
    return try [computed, rasterized].map { target in try target.raster(.rgba16) }
}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.gpu, .serialized) struct VectorSceneTests {
    @Test func aRepaintedSceneShowsItsNewInkOverTheOutlinesOfTheOldAndAnyRingDrawsThem() async throws {
        let device = try GPU.current.device
        let library = try PipelineLibrary(device: device, bundle: VectorScene.shaders)
        let (ring, other) = (try FrameRing(device: device), try FrameRing(device: device))
        let red = VectorScene(paths: [VectorPath(subpaths: .connecting(rectangle(x: 8, y: 4, width: 12, height: 20)), fillColor: SIMD4(1, 0, 0, 1))], width: 32, height: 28)
        let green = red.painted { _, colors in (.init(SIMD4(0, 1, 0, 1)), .init(colors.stroke), .blending_mode_code_normal) }
        let first = try await red.prepared(on: ring, using: library)
        let second = try await green.prepared(on: other, using: library)
        #expect(second.buffers.outlines.segments === first.buffers.outlines.segments)
        func expected(_ ink: SIMD4<Float16>) -> Raster<SIMD4<Float16>> { Raster(width: 32, height: 28) { x, y in (8..<20).contains(x) && (4..<24).contains(y) ? ink : .zero } }
        let target = try device.output(.rgba16, 32, 28, usage: [.shaderRead, .shaderWrite])
        _ = try await other.submit { graph throws(RenderingError) in try graph.encode(first.passes(into: target)) }.completion()
        expectNoDifference(try target.raster(.rgba16).snapped(to: expected(SIMD4(1, 0, 0, 1)), within: 0.002), expected(SIMD4(1, 0, 0, 1)))
        let routes = try await drawn(green, width: 32, height: 28).map { $0.snapped(to: expected(SIMD4(0, 1, 0, 1)), within: 0.002) }
        expectNoDifference(routes, [expected(SIMD4(0, 1, 0, 1)), expected(SIMD4(0, 1, 0, 1))])
    }

    @Test func aDashedStrokeFarFromTheOriginShowsItsImageOnBothRoutes() async throws {
        let device = try GPU.current.device
        let origin = CGFloat(1 << 25)
        let path = CGMutablePath()
        path.move(to: CGPoint(x: origin, y: origin))
        path.addLine(to: CGPoint(x: origin + 24, y: origin))
        let stroke = VectorPath(stroking: path, color: .one, width: 4, dash: [4, 4], phase: 2, transform: .init(translationX: -origin, y: 4 - origin))
        let image = try device.texture(.rgba32, 24, 8) { x, _ in SIMD4<Float>(Float(x) / 8, 0, 0, 0.5) }
        let scene = VectorScene(paths: [stroke], width: 24, height: 8).painted { _, _ in (.init(image: image), .init(.zero), .blending_mode_code_normal) }
        let expected = Raster<SIMD4<Float16>>(width: 24, height: 8) { x, y in (2..<6).contains(y) && (x + 2) % 8 < 4 ? SIMD4(Float16(x) / 8, 0, 0, 0.5) : .zero }
        let routes = try await drawn(scene, width: 24, height: 8).map { $0.snapped(to: expected, within: 0.002) }
        expectNoDifference(routes, [expected, expected])
    }

    @Test func aSceneInAnOpenPassCoversWhatThatHoldsAsMuchAsItsInkDoes() async throws {
        let device = try GPU.current.device
        let ring = try FrameRing(device: device)
        let scene = VectorScene(paths: [VectorPath(subpaths: .connecting(rectangle(x: 5, y: 2, width: 11, height: 4)), fillColor: SIMD4(1, 0, 0, 0.5))], width: 24, height: 8)
        let command = try await scene.prepared(on: ring, using: PipelineLibrary(device: device, bundle: VectorScene.shaders)).renderCommand
        let target = try device.output(.rgba16, 24, 8, usage: [.shaderRead, .renderTarget])
        let held = Pass.render(into: target, clear: MTLClearColorMake(0, 0, 1, 1)) { command }
        _ = try await ring.submit { graph throws(RenderingError) in try graph.encode(held) }.completion()
        let expected = Raster<SIMD4<Float16>>(width: 24, height: 8) { x, y in (5..<16).contains(x) && (2..<6).contains(y) ? SIMD4(0.5, 0, 0.5, 1) : SIMD4(0, 0, 1, 1) }
        expectNoDifference(try target.raster(.rgba16).snapped(to: expected, within: 0.002), expected)
    }

    @Test func aPictureIsNotPaintedIntoItself() async throws {
        let device = try GPU.current.device
        let picture = try device.output(.rgba8, 24, 8)
        let scene = VectorScene(paths: [VectorPath(subpaths: .connecting(rectangle(x: 5, y: 2, width: 11, height: 4)), fillColor: .one)], width: 24, height: 8).painted { _, _ in
            (.init(image: picture), .init(.zero), .blending_mode_code_normal)
        }
        await #expect(throws: RenderingError.unmet(.disjointStorage)) { try await Renderer.shared(for: device).run([.vector(scene, into: picture)]) }
    }

    @Test func nestedClipsAnEvenOddHoleAndABlendModeSurviveTheSceneOnBothRoutes() async throws {
        let backdrop = VectorPath(subpaths: .connecting(rectangle(x: 2, y: 2, width: 33, height: 23)), fillColor: SIMD4(0.8, 0.5, 0.25, 1))
        let layer = VectorPath(
            subpaths: .connecting(rectangle(x: 4, y: 3, width: 29, height: 21) + rectangle(x: 12, y: 8, width: 9, height: 8)), fillColor: SIMD4(0.25, 0.8, 0.5, 1), fillRule: .even_odd,
            blendMode: .blending_mode_code_multiply,
            clips: [
                VectorClip(subpaths: .connecting(rectangle(x: 6, y: 4, width: 23, height: 18)), opacity: 0.5),
                VectorClip(subpaths: .connecting(rectangle(x: 9, y: 6, width: 18, height: 14)), opacity: 0.5)
            ])
        let scene = VectorScene(paths: [backdrop, layer], width: 43, height: 29, configuration: .init(tileSize: 8))
        let expected = Raster<SIMD4<Float16>>(width: 43, height: 29) { x, y in
            let covered = (2..<35).contains(x) && (2..<25).contains(y)
            let multiplied = (9..<27).contains(x) && (6..<20).contains(y) && !((12..<21).contains(x) && (8..<16).contains(y))
            return covered ? multiplied ? SIMD4(0.65, 0.475, 0.21875, 1) : SIMD4(0.8, 0.5, 0.25, 1) : .zero
        }
        let routes = try await drawn(scene, width: 43, height: 29).map { $0.snapped(to: expected, within: 0.004) }
        expectNoDifference(routes, [expected, expected])
    }
}
