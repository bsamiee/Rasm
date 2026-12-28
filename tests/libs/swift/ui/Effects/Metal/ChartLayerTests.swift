internal import ChartsLayout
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
            try frame.encode([BinLayer(across: place, up: place, colors: colors)], into: output, size: CGSize(width: 64, height: 64), in: .idle, session: session, graph: &graph)
        }.completion()
        return try output.raster(.rgba32)
    }

    @Test(arguments: [-.infinity...0, 0...(.infinity), -.greatestFiniteMagnitude...(.greatestFiniteMagnitude)] as [ClosedRange<Float>]) func aSpanWithoutMeaningIsRefused(_ span: ClosedRange<Float>) async {
        let axis = ChartAxis(from: Double(span.lowerBound), to: Double(span.upperBound))
        await #expect(throws: RenderingError.unmet(.parameters)) { try await drawn(ColorScale(0...1, colors: [.one]), on: ChartFrame(across: axis, up: Self.unit.up)) }
        await #expect(throws: RenderingError.unmet(.parameters)) { try await drawn(ColorScale(span, colors: [.one])) }
    }

    @Test(arguments: [([], false), ([.one], true)] as [([SIMD4<Float>], Bool)]) func aRampWithoutColorsDrawsNothing(colors: [SIMD4<Float>], isShown: Bool) async throws {
        let picture = try await drawn(ColorScale(0...1, colors: colors))
        #expect(picture.values.contains { pixel in pixel != .zero } == isShown)
    }

    @Test func aChartNamesTheNumbersOutOfTheirRangeAndNoOther() throws {
        let frame = EffectFrame(size: CGSize(width: 64, height: 64))
        let field = FlowField(ChartPicture(try GPU.current.device.texture(.rgba32, 8, 8) { _, _ in .one }, across: 0...1, up: 0...1))
        let (colors, rows) = (ColorScale(0...0, colors: [.one]).contoured(every: 0.1), BarLayer.Rows(across: (low: .rows, high: .rows), up: (low: .rows, high: .rows)))
        let layers: [any ChartLayer] = [
            MarkLayer(MarkLayer.Rows(across: .rows, up: .rows), crowding: MarkLayer.Crowding(.init(), colors: colors)), BarLayer(rows), BinLayer(across: .rows, up: .rows, colors: colors),
            SeriesLayer([SeriesLayer.Line(.rows, medium: .chalk)]), StreakLayer(field, colors: colors), ArrowLayer(field, lengths: 0...0, colors: colors), TrailLayer(field, time: 0, medium: .chalk, colors: colors)
        ]
        let faults: [any ChartLayer] = [
            BarLayer(rows, glow: .init(radius: 1, strength: 2, falloff: 3)), StreakLayer(field, colors: colors, steps: 1_000), TrailLayer(field, time: 0, stations: 1_000, colors: colors),
            SeriesLayer([SeriesLayer.Line(.rows, medium: vector_medium.chalk.with { chalk in chalk.rim = 2 })])
        ]
        #expect(Self.unit.refusals(of: layers, in: frame) == [])
        #expect(RadialGauge(0.5, width: 0.1, ramp: [.light(.one)]).refusals(in: frame) == [])
        #expect(Self.unit.refusals(of: faults, in: frame).map(\.place) == ["chart_glow.strength", "chart_flow.steps", "chart_trails.stations", "vector_medium.rim"])
    }
}
