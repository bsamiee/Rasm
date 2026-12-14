internal import Benchmark
internal import BenchmarkSupport
internal import Effects
internal import Foundation
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import simd

// --- [MODELS] --------------------------------------------------------------------------

private struct PassTimingFixture: Sendable {
    let renderer: Renderer
    let passes: [Pass]
}

// --- [OPERATIONS] ----------------------------------------------------------------------

private func makePassTimingFixture(width: Int, height: Int) throws(RenderingError) -> PassTimingFixture {
    let renderer = try Renderer.shared
    let device = renderer.device
    var lcg = DeterministicLCG(seed: BenchScales.seedBase ^ 0xA101)
    let points = (0..<8_192).map { _ in SIMD2<Float>(lcg.nextUnit(), lcg.nextUnit()) }
    let pointBuffer = try makeBuffer(points, device: device)
    let densityOut = try makeTexture(device: device, width: width, height: height, pixelFormat: .rgba16Float, usage: [.shaderRead, .shaderWrite])
    let terrain = try scalarR16Texture(device: device, width: width, height: height, frame: 0)
    let hillOut = try makeTexture(device: device, width: width, height: height, pixelFormat: .rgba16Float, usage: [.shaderRead, .shaderWrite])
    let grid = ChartVisualization.DensityGrid(origin: .zero, dimensions: SIMD2(64, 64), cellSize: 1 / 64)
    let region = PlotRegion(minimum: .zero, extent: SIMD2(1, 1))
    let ramp = defaultVisualizationRamp()
    let densityPasses = try ChartVisualization.density(pointBuffer, count: points.count, into: densityOut, grid: grid, viewport: region, ramp: ramp, referenceCount: 8, scale: .logarithmic)
    let hillPass = try RasterVisualization.hillshade(
        terrain, into: hillOut, cellSize: SIMD2(1, 1), exaggeration: 2, lights: [RasterVisualization.TerrainLight(toward: simd_normalize(SIMD3(0.5, 0.5, 1)))], ramp: ramp)
    return PassTimingFixture(renderer: renderer, passes: densityPasses + [hillPass])
}

// --- [COMPOSITION] ---------------------------------------------------------------------

internal enum PipelineSuite {
    internal static func register() {
        let measurement = Measurement.current

        let passMetrics = ["clear", "accumulate", "resolve", "hillshade"].map(MetalMetrics.passNs)
        Benchmark("Pipeline.passTimings", configuration: measurement.configuration(tags: ["resolution": "1920x1080"], timing: [MetalMetrics.gpuNs] + passMetrics)) {
            (benchmark: Benchmark, fixture: PassTimingFixture) in
            let metrics = try await fixture.renderer.run(fixture.passes, bundle: EffectLibrary.bundle, measurePasses: true)
            benchmark.stopMeasurement()
            let durations = metrics.passTimings.compactMap(\.duration)
            let _: Void =
                switch durations.count == passMetrics.count {
                case true: zip(passMetrics, durations).forEach { metric, duration in benchmark.measurement(metric, elapsedNanoseconds(duration)) }
                case false: benchmark.error("\(durations.count) of \(passMetrics.count) passes returned a duration")
                }
            benchmark.measurement(MetalMetrics.gpuNs, Int(((metrics.gpuEndTime - metrics.gpuStartTime) * 1e9).rounded()))
        } setup: { () throws(RenderingError) in
            try makePassTimingFixture(width: 1_920, height: 1_080)
        }

        Benchmark("Pipeline.compileCold", configuration: measurement.configuration(tags: ["function": "clear_glass_effect"])) { (_, library: PipelineLibrary) in
            blackHole(try await library.computePipeline(functionName: "clear_glass_effect", constantValues: [0: .uint32(.random(in: 1_024 ... .max))]))
        } setup: { () throws(RenderingError) in
            try EffectLibrary.pipelineLibrary(on: Renderer.shared.device)
        }
    }
}
