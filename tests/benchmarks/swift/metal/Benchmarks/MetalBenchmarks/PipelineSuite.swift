internal import Benchmark
internal import BenchmarkSupport
internal import Effects
internal import Foundation
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import Synchronization
internal import simd

// --- [MODELS] --------------------------------------------------------------------------

private struct PassTimingScene: Sendable {
    let renderer: Renderer
    let density: any MTLTexture
    let hillshade: any MTLTexture
    let frames: [[Pass]]
    let digests: [UInt64]
    let bytes: Int

    init(resolution: Resolution) async throws(any Error) {
        renderer = try Renderer.shared
        let device = renderer.device
        let density = try makeTexture(device: device, width: resolution.width, height: resolution.height, usage: [.shaderRead, .shaderWrite])
        let hillshade = try makeTexture(device: device, width: resolution.width, height: resolution.height, usage: [.shaderRead, .shaderWrite])
        let grid = ChartVisualization.DensityGrid(origin: .zero, dimensions: SIMD2(64, 64), cellSize: 1 / 64)
        let region = PlotRegion(minimum: .zero, extent: SIMD2(1, 1))
        let ramp = defaultVisualizationRamp()
        let lights = [RasterVisualization.TerrainLight(toward: simd_normalize(SIMD3(0.5, 0.5, 1)))]
        self.density = density
        self.hillshade = hillshade
        let built = try [UInt32(0), 1].map { frame throws(RenderingError) -> (passes: [Pass], bytes: Int) in
            var lcg = DeterministicLCG(seed: workloadSeed ^ 0xA101 ^ frame)
            let points = (0..<8_192).map { _ in SIMD2<Float>(lcg.nextUnit(), lcg.nextUnit()) }
            let pointBuffer = try makeBuffer(points, device: device)
            let terrain = try scalarR16Texture(device: device, width: resolution.width, height: resolution.height, frame: frame)
            let passes =
                try ChartVisualization.density(pointBuffer, count: points.count, into: density, grid: grid, viewport: region, ramp: ramp, referenceCount: 8) + [
                    RasterVisualization.hillshade(terrain, into: hillshade, cellSize: SIMD2(1, 1), exaggeration: 2, lights: lights, ramp: ramp)
                ]
            return (passes, density.allocatedSize + hillshade.allocatedSize + terrain.allocatedSize + pointBuffer.allocatedSize)
        }
        frames = built.map(\.passes)
        bytes = built.first?.bytes ?? 0
        _ = try await renderer.run(frames[0], bundle: EffectLibrary.bundle)
        let first = try await Self.outputDigest(density: density, hillshade: hillshade, on: renderer)
        _ = try await renderer.run(frames[1], bundle: EffectLibrary.bundle)
        let second = try await Self.outputDigest(density: density, hillshade: hillshade, on: renderer)
        digests = try alternating(first, second, for: "Pipeline.passTimings")
    }

    func verify(frame: Int) async throws(any Error) {
        let actual = try await Self.outputDigest(density: density, hillshade: hillshade, on: renderer)
        try requireWorkload(actual == digests[frame], or: .frameChanged("Pipeline.passTimings"))
    }

    private static func outputDigest(density: any MTLTexture, hillshade: any MTLTexture, on renderer: Renderer) async throws(any Error) -> UInt64 {
        let first = try await digest(of: .texture(density), for: "Pipeline.passTimings", on: renderer)
        let second = try await digest(of: .texture(hillshade), for: "Pipeline.passTimings", on: renderer)
        return foldDigest(first, word: second)
    }
}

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
        Resolution.hdOnly.forEach { resolution in
            let last = Mutex<(scene: PassTimingScene, frame: Int)?>(nil)
            let metrics = [MetalMetrics.gpuNs, MetalMetrics.gpuBytes, MetalMetrics.gpuPasses] + passMetrics
            Benchmark("Pipeline.passTimings", configuration: measurement.configuration(tags: ["resolution": resolution.label], timing: metrics)) { (benchmark: Benchmark, scene: PassTimingScene) in
                let frame = benchmark.currentIteration % scene.frames.count
                let result = try await scene.renderer.run(scene.frames[frame], bundle: EffectLibrary.bundle, measurePasses: true)
                benchmark.stopMeasurement()
                last.withLock { held in held = (scene, frame) }
                let durations =
                    switch result.passTimings.compactMap(\.duration) {
                    case let values where values.count == passMetrics.count && values.count == result.passTimings.count: values
                    case let values: throw WorkloadFailure.intervalMissing("\(values.count) durations for \(result.passTimings.count) passes, expected \(passMetrics.count)")
                    }
                zip(passMetrics, durations).forEach { metric, duration in benchmark.measurement(metric, elapsedNanoseconds(duration)) }
                benchmark.measurement(MetalMetrics.gpuNs, Int(((result.gpuEndTime - result.gpuStartTime) * 1e9).rounded()))
                benchmark.measurement(MetalMetrics.gpuBytes, scene.bytes)
                benchmark.measurement(MetalMetrics.gpuPasses, result.passTimings.count)
            } setup: {
                try await PassTimingScene(resolution: resolution)
            } teardown: {
                switch last.withLock({ held in held.take() }) {
                case let held?: try await held.scene.verify(frame: held.frame)
                case nil: ()
                }
            }
        }

        let function = "image_clear_glass"
        Benchmark("Pipeline.compileCold", configuration: measurement.configuration(tags: ["function": function])) { (benchmark: Benchmark, cold: ColdCompiler) in
            let descriptor = cold.descriptor(specializing: function, iteration: benchmark.currentIteration)
            benchmark.startMeasurement()
            let pipeline = try await cold.compiler.makeComputePipelineState(descriptor: descriptor, dynamicLinkingDescriptor: nil, compilerTaskOptions: nil)
            benchmark.stopMeasurement()
            blackHole(pipeline)
            try requireWorkload(pipeline.maxTotalThreadsPerThreadgroup > 0, or: .pixelsInvalid("Pipeline.compileCold"))
        } setup: {
            try ColdCompiler(device: Renderer.shared.device)
        }
    }
}
