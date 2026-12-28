internal import CoreGraphics
internal import Fixtures
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import TestSupport
internal import Testing
internal import Vector
internal import VectorLayout

@testable internal import Effects

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.gpu) struct ChartLayerTests {
    private static let unit = ChartFrame(across: ChartAxis(from: 0, to: 1), up: ChartAxis(from: 0, to: 1))

    private func drawn(_ colors: ColorScale, on frame: ChartFrame = unit) async throws -> Raster<SIMD4<Float>> {
        let device = try GPU.current.device
        let place = try ChartColumn([Float](repeating: 0.5, count: 4), on: device)
        let (output, session) = (try device.output(.rgba32, 64, 64), ComputeEffectSession(device: device))
        _ = try await FrameRing(device: device, depth: .double).submit { graph throws(RenderingError) in
            let cells = MarkLayer(ChartRows(across: place, up: place), shapes: [], cells: ChartCells(colors: colors))
            try frame.encode([cells], into: output, size: CGSize(width: 64, height: 64), in: .idle, session: session, graph: &graph)
        }.completion()
        return try output.raster(.rgba32)
    }

    @Test(arguments: [-.infinity...0, 0...(.infinity), -.greatestFiniteMagnitude...(.greatestFiniteMagnitude)] as [ClosedRange<Float>]) func aSpanWithoutMeaningIsRefused(
        _ span: ClosedRange<Float>
    ) async {
        let axis = ChartAxis(from: Double(span.lowerBound), to: Double(span.upperBound))
        await #expect(throws: RenderingError.unmet(.parameters)) { try await drawn(ColorScale(0...1, colors: [.one]), on: ChartFrame(across: axis, up: Self.unit.up)) }
        await #expect(throws: RenderingError.unmet(.parameters)) { try await drawn(ColorScale(span, colors: [.one])) }
    }

    @Test(arguments: [([], false), ([.one], true)] as [([SIMD4<Float>], Bool)]) func aRampWithoutColorsDrawsNothing(colors: [SIMD4<Float>], isShown: Bool) async throws {
        let picture = try await drawn(ColorScale(0...1, colors: colors))
        #expect(picture.values.contains { pixel in pixel != .zero } == isShown)
    }
}
