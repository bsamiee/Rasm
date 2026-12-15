internal import Benchmark
internal import BenchmarkSupport
internal import Effects
internal import Foundation
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import Synchronization
internal import simd

// --- [MODELS] --------------------------------------------------------------------------

/// Frames alternate seeded points and terrain through the same density and hillshade targets, and `digests` hold each frame's output after setup ran it.
private struct PassTimingFixture: Sendable {
    let renderer: Renderer
    let density: any MTLTexture
    let hillshade: any MTLTexture
    let frames: [[Pass]]
    let digests: [Int]

    init(width: Int, height: Int) async throws(any Error) {
        renderer = try Renderer.shared
        let device = renderer.device
        let density = try makeTexture(device: device, width: width, height: height, usage: [.shaderRead, .shaderWrite])
        let hillshade = try makeTexture(device: device, width: width, height: height, usage: [.shaderRead, .shaderWrite])
        let grid = ChartVisualization.DensityGrid(origin: .zero, dimensions: SIMD2(64, 64), cellSize: 1 / 64)
        let region = PlotRegion(minimum: .zero, extent: SIMD2(1, 1))
        let ramp = defaultVisualizationRamp()
        let lights = [RasterVisualization.TerrainLight(toward: simd_normalize(SIMD3(0.5, 0.5, 1)))]
        self.density = density
        self.hillshade = hillshade
        frames = try [UInt32(0), 1].map { frame throws(RenderingError) in
            var lcg = DeterministicLCG(seed: BenchScales.seedBase ^ 0xA101 ^ frame)
            let points = (0..<8_192).map { _ in SIMD2<Float>(lcg.nextUnit(), lcg.nextUnit()) }
            let terrain = try scalarR16Texture(device: device, width: width, height: height, frame: frame)
            return try ChartVisualization.density(makeBuffer(points, device: device), count: points.count, into: density, grid: grid, viewport: region, ramp: ramp, referenceCount: 8)
                + [RasterVisualization.hillshade(terrain, into: hillshade, cellSize: SIMD2(1, 1), exaggeration: 2, lights: lights, ramp: ramp)]
        }
        _ = try await renderer.run(frames[0], bundle: EffectLibrary.bundle)
        let first = try await Self.outputDigest(density: density, hillshade: hillshade, on: renderer)
        _ = try await renderer.run(frames[1], bundle: EffectLibrary.bundle)
        let second = try await Self.outputDigest(density: density, hillshade: hillshade, on: renderer)
        digests = [first, second]
        switch first == second {
        case true: throw WorkloadFailure.framesAlike("Pipeline.passTimings")
        case false: ()
        }
    }

    func verify(frame: Int) async throws(any Error) {
        switch try await Self.outputDigest(density: density, hillshade: hillshade, on: renderer) == digests[frame] {
        case true: ()
        case false: throw WorkloadFailure.frameChanged("Pipeline.passTimings")
        }
    }

    private static func outputDigest(density: any MTLTexture, hillshade: any MTLTexture, on renderer: Renderer) async throws(any Error) -> Int {
        [try await digest(of: .texture(density), for: "Pipeline.passTimings", on: renderer), try await digest(of: .texture(hillshade), for: "Pipeline.passTimings", on: renderer)].hashValue
    }
}

/// Metal keys its in-process and system shader caches on the specialized function name beside the AIR and constant values, so a name unique to each
/// iteration of a run compiles the unchanged production kernel past both caches, where a repeated name answers from them. Metal refuses a name that is
/// no identifier, so each joins the function, a token drawn once per run, and the iteration.
private struct ColdCompiler: Sendable {
    let library: any MTLLibrary
    let compiler: any MTL4Compiler
    let token = UInt64.random(in: .min ... .max)

    init(device: any MTLDevice) throws(any Error) {
        library = try PipelineLibrary.loadEffectsLibrary(device: device, bundle: EffectLibrary.bundle)
        compiler = try device.makeCompiler(descriptor: MTL4CompilerDescriptor())
    }

    func descriptor(specializing function: String, iteration: Int) -> MTL4ComputePipelineDescriptor {
        let base = MTL4LibraryFunctionDescriptor()
        base.library = library
        base.name = function
        let specialized = MTL4SpecializedFunctionDescriptor()
        specialized.functionDescriptor = base
        specialized.specializedName = "\(function)_\(token)_\(iteration)"
        let descriptor = MTL4ComputePipelineDescriptor()
        descriptor.computeFunctionDescriptor = specialized
        return descriptor
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

internal enum PipelineSuite {
    internal static func register() {
        let measurement = Measurement.current

        let passMetrics = ["clear", "accumulate", "resolve", "hillshade"].map(MetalMetrics.passNs)
        BenchScales.singleHD.forEach { width, height in
            let last = Mutex<(fixture: PassTimingFixture, frame: Int)?>(nil)
            Benchmark("Pipeline.passTimings", configuration: measurement.configuration(tags: ["resolution": "\(width)x\(height)"], timing: [MetalMetrics.gpuNs] + passMetrics)) {
                (benchmark: Benchmark, fixture: PassTimingFixture) in
                let frame = benchmark.currentIteration % fixture.frames.count
                let metrics = try await fixture.renderer.run(fixture.frames[frame], bundle: EffectLibrary.bundle, measurePasses: true)
                benchmark.stopMeasurement()
                last.withLock { held in held = (fixture, frame) }
                let durations =
                    switch metrics.passTimings.compactMap(\.duration) {
                    case let values where values.count == passMetrics.count && values.count == metrics.passTimings.count: values
                    case let values: throw WorkloadFailure.intervalMissing("\(values.count) durations for \(metrics.passTimings.count) passes, expected \(passMetrics.count)")
                    }
                zip(passMetrics, durations).forEach { metric, duration in benchmark.measurement(metric, elapsedNanoseconds(duration)) }
                benchmark.measurement(MetalMetrics.gpuNs, Int(((metrics.gpuEndTime - metrics.gpuStartTime) * 1e9).rounded()))
            } setup: {
                try await PassTimingFixture(width: width, height: height)
            } teardown: {
                switch last.withLock({ held in held.take() }) {
                case let held?: try await held.fixture.verify(frame: held.frame)
                case nil: ()
                }
            }
        }

        let function = "image_clear_glass"
        Benchmark("Pipeline.compileCold", configuration: measurement.configuration(tags: ["function": function])) { (benchmark: Benchmark, cold: ColdCompiler) in
            let descriptor = cold.descriptor(specializing: function, iteration: benchmark.currentIteration)
            benchmark.startMeasurement()
            blackHole(try await cold.compiler.makeComputePipelineState(descriptor: descriptor, dynamicLinkingDescriptor: nil, compilerTaskOptions: nil))
            benchmark.stopMeasurement()
        } setup: {
            try ColdCompiler(device: Renderer.shared.device)
        }
    }
}
