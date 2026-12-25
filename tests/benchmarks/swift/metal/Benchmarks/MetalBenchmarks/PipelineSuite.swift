internal import Benchmark
internal import BenchmarkSupport
internal import Effects
internal import Foundation
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import Synchronization
internal import simd

// --- [FIXTURES] ------------------------------------------------------------------------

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
        let grid = try ChartVisualization.DensityGrid(origin: .zero, dimensions: SIMD2(64, 64), cellSize: 1 / 64)
        let region = try PlotRegion(minimum: .zero, extent: SIMD2(1, 1))
        let ramp = try defaultVisualizationRamp()
        let lights = [try RasterVisualization.TerrainLight(toward: simd_normalize(SIMD3(0.5, 0.5, 1)))]
        self.density = density
        self.hillshade = hillshade
        let built = try [UInt32(0), 1].map { frame throws(RenderingError) -> (passes: [Pass], terrain: any MTLTexture, bytes: Int) in
            var lcg = DeterministicLCG(seed: workloadSeed ^ 0xA101 ^ frame)
            let points = (0..<8_192).map { _ in SIMD2<Float>(lcg.nextUnit(), lcg.nextUnit()) }
            let pointBuffer = try makeBuffer(points, device: device)
            let terrain = try scalarR16Texture(device: device, width: resolution.width, height: resolution.height, frame: frame)
            let passes =
                try ChartVisualization.density(pointBuffer, count: points.count, into: density, grid: grid, viewport: region, ramp: ramp, referenceCount: 8) + [
                    RasterVisualization.hillshade(terrain, into: hillshade, cellSize: SIMD2(1, 1), exaggeration: 2, lights: lights, ramp: ramp)
                ]
            return (passes, terrain, density.allocatedSize + hillshade.allocatedSize + terrain.allocatedSize + pointBuffer.allocatedSize)
        }
        frames = built.map(\.passes)
        try await prepareOnGPU(on: device, label: "Layout") { graph throws(RenderingError) in try graph.optimizeForGPU([density, hillshade] + built.map(\.terrain)) }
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
    let archiveBytes: Int
    let libraryBytes: Int
    let token = UInt64.random(in: .min ... .max)

    init(device: any MTLDevice, function: String) async throws(any Error) {
        library = try PipelineLibrary.loadEffectsLibrary(device: device, bundle: EffectLibrary.bundle)
        compiler = try device.makeCompiler(descriptor: MTL4CompilerDescriptor())
        let archive = FileManager.default.temporaryDirectory.appending(path: "\(token).mtl4archive")
        defer { try? FileManager.default.removeItem(at: archive) }
        let captured = try PipelineLibrary(device: device, bundle: EffectLibrary.bundle, capture: .captureBinaries)
        _ = try await captured.pipeline(for: ComputeRequest(function))
        try await captured.serializeArchive(to: archive)
        archiveBytes = try Self.size(of: archive)
        libraryBytes = try (EffectLibrary.bundle.resources.urls(forResourcesWithExtension: "metallib", subdirectory: nil) ?? []).reduce(0) { total, file in try total + Self.size(of: file) }
        try requireWorkload(archiveBytes > 0 && libraryBytes > 0, or: .pixelsInvalid("Pipeline.compileCold"))
    }

    private static func size(of file: URL) throws(any Error) -> Int { try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0 }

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
        let resolution = Resolution.fullHD
        let measurement = Measurement.current

        let passMetrics = [
            "Buffer fill": MetalMetrics.passNs("clear"), "density_accumulate": MetalMetrics.passNs("accumulate"), "density_resolve": MetalMetrics.passNs("resolve"),
            "hillshade": MetalMetrics.passNs("hillshade")
        ]
        let expectedPasses = Set(passMetrics.keys)
        let metrics = [MetalMetrics.gpuNs, MetalMetrics.gpuBytes, MetalMetrics.gpuPasses] + passMetrics.sorted { left, right in left.key < right.key }.map(\.value)
        let last = Mutex<(scene: PassTimingScene, frame: Int)?>(nil)
        Benchmark("Pipeline.passTimings", configuration: measurement.configuration(tags: ["resolution": resolution.label], timing: metrics)) { (benchmark: Benchmark, scene: PassTimingScene) in
            let frame = benchmark.currentIteration % scene.frames.count
            let result = try await scene.renderer.run(scene.frames[frame], bundle: EffectLibrary.bundle, measurePasses: true)
            benchmark.stopMeasurement()
            last.withLock { held in held = (scene, frame) }
            try requireWorkload(
                result.passTimings.count == expectedPasses.count && Set(result.passTimings.lazy.map(\.label)) == expectedPasses,
                or: .intervalMissing("\(benchmark.name): expected \(expectedPasses.sorted()), received \(result.passTimings.map(\.label))"))
            try result.passTimings.forEach { timing in
                let nanoseconds = timing.duration.flatMap { Int(exactly: ($0 / .nanoseconds(1)).rounded(.towardZero)) }
                switch (passMetrics[timing.label], nanoseconds) {
                case (let metric?, let value?) where value > 0: benchmark.measurement(metric, value)
                default: throw WorkloadFailure.intervalMissing("\(benchmark.name): invalid duration for \(timing.label), \(timing.sample.elapsedTicks) ticks at \(timing.timestampFrequency) Hz")
                }
            }
            benchmark.measurement(MetalMetrics.gpuNs, try gpuNanoseconds(result, for: benchmark.name))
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

        ["image_layer_styles", "viewport_ground_reflection"].forEach { function in
            Benchmark("Pipeline.compileCold", configuration: measurement.configuration(tags: ["function": function], timing: [MetalMetrics.archiveBytes, MetalMetrics.libraryBytes])) {
                (benchmark: Benchmark, cold: ColdCompiler) in
                let descriptor = cold.descriptor(specializing: function, iteration: benchmark.currentIteration)
                benchmark.startMeasurement()
                let pipeline = try await cold.compiler.makeComputePipelineState(descriptor: descriptor, dynamicLinkingDescriptor: nil, compilerTaskOptions: nil)
                benchmark.stopMeasurement()
                blackHole(pipeline)
                try requireWorkload(pipeline.maxTotalThreadsPerThreadgroup > 0, or: .pixelsInvalid("Pipeline.compileCold"))
                benchmark.measurement(MetalMetrics.archiveBytes, cold.archiveBytes)
                benchmark.measurement(MetalMetrics.libraryBytes, cold.libraryBytes)
            } setup: {
                try await ColdCompiler(device: Renderer.shared.device, function: function)
            }
        }
    }
}
