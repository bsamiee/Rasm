internal import CoreGraphics
internal import CustomDump
@unsafe @preconcurrency internal import Metal
internal import TestSupport
internal import Testing
internal import VectorLayout
internal import simd

@testable internal import Rendering

// --- [FIXTURES] ------------------------------------------------------------------------

private func rectangle(x: Float, y: Float, width: Float, height: Float) -> [VectorSegment] {
    let corners = [SIMD2(x, y), SIMD2(x + width, y), SIMD2(x + width, y + height), SIMD2(x, y + height)]
    return zip(corners, corners.dropFirst() + [corners[0]]).map { start, end in .line(start, end) }
}

private func expectDrawn(
    _ scene: VectorScene, width: Int, height: Int, within tolerance: Float, sourceLocation: SourceLocation = #Testing::sourceLocation, expected: (_ x: Int, _ y: Int) -> SIMD4<Float>
) async throws {
    let device = try MetalDevice.current
    let computed = try device.makeTexture(width: width, height: height, pixelFormat: .rgba16Float, usage: .shaderWrite)
    let rasterized = try device.makeTexture(width: width, height: height, pixelFormat: .rgba16Float, usage: .renderTarget)
    _ = try await Renderer.shared(for: device).run([.vector(scene, into: computed), .vector(scene, into: rasterized)])
    let picture = (0..<(width * height)).map { expected($0 % width, $0 / width) }
    try ["compute": computed, "raster": rasterized].forEach { route, target in
        let pixels = try target.texels(as: SIMD4<Float16>.self).map(SIMD4<Float>.init)
        let wrong = zip(pixels, picture).enumerated().first { _, pair in pair.0.snapped(to: pair.1, within: tolerance) != pair.1 }
        #expect(wrong == nil, "\(route) at (\((wrong?.offset ?? 0) % width), \((wrong?.offset ?? 0) / width))", sourceLocation: sourceLocation)
    }
}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.metal4, .serialized) struct VectorSceneTests {

    // --- [BUFFERS]

    @Test func everyResolveBufferHoldsTheRecordItsSlotDeclares() async throws {
        let bindings = try await PipelineLibrary(device: MetalDevice.current).reflectComputeBindings(functionName: "vector_resolve_compute")
        try bindings.expectBuffer(VectorView.self, at: 0)
        try bindings.expectBuffer(VectorShape.self, at: 1)
        try bindings.expectBuffer(VectorPlacement.self, at: 2)
        try bindings.expectBuffer(VectorTile.self, at: 3)
        try bindings.expectBuffer(VectorTileSegment.self, at: 4)
        try bindings.expectBuffer(VectorTileBin.self, at: 5)
        try bindings.expectBuffer(VectorTileReference.self, at: 6)
        try bindings.expectBuffer(VectorPaintRecord.self, at: 7)
        try bindings.expectBuffer(VectorGradientStop.self, at: 8)
        try bindings.expectBuffer(VectorMeshPoint.self, at: 9)
    }

    @Test func repaintingKeepsTheOutlinesAndAnotherRingRefusesThem() async throws {
        let device = try MetalDevice.current
        let library = try PipelineLibrary(device: device)
        let ring = try FrameRing(device: device, depth: .double)
        let target = try device.makeTexture(width: 32, height: 32)
        let scene = VectorGeometry.buildScene(paths: [VectorPath(segments: rectangle(x: 8, y: 4, width: 12, height: 20), fillColor: SIMD4(1, 0, 0, 1))], viewportWidth: 32, viewportHeight: 32)
        let red = try await scene.makeBuffers(frameRing: ring, pipelineLibrary: library)
        let green = try await scene.painted { _, path in (.init(SIMD4(0, 1, 0, 1)), .init(path.strokeColor), .normal) }.makeBuffers(frameRing: ring, pipelineLibrary: library)
        #expect(green.outlines.segments === red.outlines.segments)
        #expect(zip(green.resolveBuffers, red.resolveBuffers).map { $0 === $1 }[7] == false)

        let other = try FrameRing(device: device, depth: .double)
        await #expect(throws: RenderingError(.unmet(.sameQueue))) { _ = try await other.submit { graph throws(RenderingError) in _ = try red.bindResolve(output: target, into: &graph) } }
    }

    // --- [PICTURES]

    @Test func aDashedStrokeFarFromTheOriginShowsItsImageOnBothRoutes() async throws {
        let device = try MetalDevice.current
        let origin = CGFloat(1 << 25)
        let path = CGMutablePath()
        path.move(to: CGPoint(x: origin, y: origin))
        path.addLine(to: CGPoint(x: origin + 24, y: origin))
        let stroke = VectorPath(stroking: path, color: .one, width: 4, dash: [4, 4], phase: 2, transform: .init(translationX: -origin, y: 4 - origin))
        let image = try device.makeTexture(width: 24, height: 8, pixelFormat: .rgba32Float, usage: [.shaderRead, .shaderWrite]) { x, _ in SIMD4<Float>(Float(x) / 8, 0, 0, 0.5) }
        let scene = VectorGeometry.buildScene(paths: [stroke], viewportWidth: 24, viewportHeight: 8).painted { _, _ in (.init(image: image), .init(.zero), .normal) }

        try await expectDrawn(scene, width: 24, height: 8, within: 0x1p-10) { x, y in
            (2..<6).contains(y) && [0, 1].contains((x + 2) / 4 % 2 == 0 ? x / 2 % 1 : 2) ? SIMD4(Float(x) / 8, 0, 0, 0.5) : .zero
        }
        await #expect(throws: RenderingError(.unmet(.disjointStorage))) { _ = try await Renderer.shared(for: device).run([.vector(scene, into: image)]) }
    }

    @Test func nestedClipsAnEvenOddHoleAndABlendModeSurviveTheSceneOnBothRoutes() async throws {
        let backdrop = VectorPath(segments: rectangle(x: 2, y: 2, width: 33, height: 23), fillColor: SIMD4(0.8, 0.5, 0.25, 1))
        let layer = VectorPath(
            segments: rectangle(x: 4, y: 3, width: 29, height: 21) + rectangle(x: 12, y: 8, width: 9, height: 8), fillColor: SIMD4(0.25, 0.8, 0.5, 1), fillRule: .evenOdd, blendMode: .multiply,
            clips: [VectorClip(segments: rectangle(x: 6, y: 4, width: 23, height: 18), opacity: 0.5), VectorClip(segments: rectangle(x: 9, y: 6, width: 18, height: 14), opacity: 0.5)])
        let scene = VectorGeometry.buildScene(paths: [backdrop, layer], viewportWidth: 43, viewportHeight: 29, configuration: .init(tileSize: 8))

        try await expectDrawn(scene, width: 43, height: 29, within: 0x1p-9) { x, y in
            let covered = (2..<35).contains(x) && (2..<25).contains(y)
            let multiplied = (9..<27).contains(x) && (6..<20).contains(y) && !((12..<21).contains(x) && (8..<16).contains(y))
            return covered ? multiplied ? SIMD4(0.65, 0.475, 0.21875, 1) : SIMD4(0.8, 0.5, 0.25, 1) : .zero
        }
    }
}
