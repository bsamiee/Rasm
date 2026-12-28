internal import CustomDump
internal import Fixtures
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import TestSupport
internal import Testing

@testable internal import Effects

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.gpu) struct ChartVisualizationTests {
    @Test func aTreemapFillsEachRegionInsideItsScissor() async throws {
        let device = try GPU.current.device
        let chart = try device.output(.rgba8, 12, 6)
        let nodes: [ChartVisualization.TreemapNode] = [
            .init(normalizedRegion: try .init(minimum: .zero, extent: SIMD2(0.25, 1)), color: SIMD4(1, 0, 0, 1)),
            .init(normalizedRegion: try .init(minimum: SIMD2(0.25, 0), extent: SIMD2(0.75, 0.5)), color: SIMD4(0, 1, 0, 1)),
            .init(normalizedRegion: try .init(minimum: SIMD2(0.25, 0.5), extent: SIMD2(0.75, 0.5)), color: SIMD4(0, 0, 1, 1))
        ]
        let state = RenderState(scissors: [MTLScissorRect(x: 1, y: 1, width: 9, height: 4)])
        let draw = try ChartVisualization.treemap(nodes, into: chart, height: 0, attenuation: 1, light: SIMD3(0, 0, 1), load: .clear, state: state)
        _ = try await Renderer.shared(for: device).run([draw])
        let expected = Raster<SIMD4<UInt8>>(width: 12, height: 6) { x, y in
            switch (1..<10 ~= x && 1..<5 ~= y, x < 3, y < 3) {
            case (false, _, _): .zero
            case (true, true, _): SIMD4(255, 0, 0, 255)
            case (true, false, true): SIMD4(0, 255, 0, 255)
            case (true, false, false): SIMD4(0, 0, 255, 255)
            }
        }
        try chart.raster(.rgba8).expect(matches: expected)
    }
}
