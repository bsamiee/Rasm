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

    init(width: Int, height: Int) throws(RenderingError) {
        renderer = try Renderer.shared
        let device = renderer.device
        var lcg = DeterministicLCG(seed: BenchScales.seedBase ^ 0xA101)
        let points = (0..<8_192).map { _ in SIMD2<Float>(lcg.nextUnit(), lcg.nextUnit()) }
        let pointBuffer = try makeBuffer(points, device: device)
        let densityOut = try makeTexture(device: device, width: width, height: height, usage: [.shaderRead, .shaderWrite])
        let terrain = try scalarR16Texture(device: device, width: width, height: height, frame: 0)
        let hillOut = try makeTexture(device: device, width: width, height: height, usage: [.shaderRead, .shaderWrite])
        let grid = ChartVisualization.DensityGrid(origin: .zero, dimensions: SIMD2(64, 64), cellSize: 1 / 64)
        let region = PlotRegion(minimum: .zero, extent: SIMD2(1, 1))
        let ramp = defaultVisualizationRamp()
        let densityPasses = try ChartVisualization.density(pointBuffer, count: points.count, into: densityOut, grid: grid, viewport: region, ramp: ramp, referenceCount: 8)
        let hillPass = try RasterVisualization.hillshade(
            terrain, into: hillOut, cellSize: SIMD2(1, 1), exaggeration: 2, lights: [RasterVisualization.TerrainLight(toward: simd_normalize(SIMD3(0.5, 0.5, 1)))], ramp: ramp)
        passes = densityPasses + [hillPass]
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

internal enum PipelineSuite {
    internal static func register() {
        let measurement = Measurement.current

        let passMetrics = ["clear", "accumulate", "resolve", "hillshade"].map(MetalMetrics.passNs)
        BenchScales.singleHD.forEach { width, height in
            Benchmark("Pipeline.passTimings", configuration: measurement.configuration(tags: ["resolution": "\(width)x\(height)"], timing: [MetalMetrics.gpuNs] + passMetrics)) {
                (benchmark: Benchmark, fixture: PassTimingFixture) in
                let metrics = try await fixture.renderer.run(fixture.passes, bundle: EffectLibrary.bundle, measurePasses: true)
                benchmark.stopMeasurement()
                let durations =
                    switch metrics.passTimings.compactMap(\.duration) {
                    case let values where values.count == passMetrics.count && values.count == metrics.passTimings.count: values
                    case let values: throw WorkloadFailure.intervalMissing("\(values.count) durations for \(metrics.passTimings.count) passes, expected \(passMetrics.count)")
                    }
                zip(passMetrics, durations).forEach { metric, duration in benchmark.measurement(metric, elapsedNanoseconds(duration)) }
                benchmark.measurement(MetalMetrics.gpuNs, Int(((metrics.gpuEndTime - metrics.gpuStartTime) * 1e9).rounded()))
            } setup: {
                try PassTimingFixture(width: width, height: height)
            }
        }

        let function = "image_clear_glass"
        Benchmark("Pipeline.compileCold", configuration: measurement.configuration(tags: ["function": function])) { (benchmark: Benchmark, library: any MTLLibrary) in
            let pipelines = try PipelineLibrary(device: library.device, library: library)
            benchmark.startMeasurement()
            blackHole(try await pipelines.computePipeline(functionName: function))
            benchmark.stopMeasurement()
        } setup: {
            try PipelineLibrary.loadEffectsLibrary(device: Renderer.shared.device, bundle: EffectLibrary.bundle)
        }
    }
}
