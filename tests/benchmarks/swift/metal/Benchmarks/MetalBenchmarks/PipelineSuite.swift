internal import Benchmark
internal import BenchmarkSupport
internal import Effects
internal import Foundation
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import Viewport
internal import ViewportLayout
internal import simd

// --- [FIXTURES] ------------------------------------------------------------------------

private struct Compiler: Sendable {
    let library: any MTLLibrary
    let compiler: any MTL4Compiler
    let archiveBytes: Int
    let libraryBytes: Int
    let token = UInt64.random(in: .min ... .max)

    init(device: any MTLDevice, function: String) async throws(any Error) {
        library = try PipelineLibrary.loadEffectsLibrary(device: device, bundle: EffectLibrary.bundle)
        compiler = try device.makeCompiler(descriptor: MTL4CompilerDescriptor())
        let capture = MTL4PipelineDataSetSerializerDescriptor()
        capture.configuration = .captureBinaries
        let serializer = device.makePipelineDataSetSerializer(descriptor: capture)
        let recording = MTL4CompilerDescriptor()
        recording.pipelineDataSetSerializer = serializer
        let archive = FileManager.default.temporaryDirectory.appending(path: "\(token).mtl4archive")
        defer { try? FileManager.default.removeItem(at: archive) }
        let recorded = Self.descriptor(of: function, named: "\(function)_\(token)", in: library)
        try Self.record(recorded, with: device.makeCompiler(descriptor: recording))
        try serializer.serializeAsArchiveAndFlush(url: archive)
        archiveBytes = try Self.size(of: archive)
        libraryBytes = try (EffectLibrary.bundle.resources.urls(forResourcesWithExtension: "metallib", subdirectory: nil) ?? []).reduce(0) { total, file in try total + Self.size(of: file) }
    }

    func compile(_ function: String, iteration: Int) async throws(any Error) -> any MTLComputePipelineState {
        let descriptor = Self.descriptor(of: function, named: "\(function)_\(token)_\(iteration)", in: library)
        return try await compiler.makeComputePipelineState(descriptor: descriptor, dynamicLinkingDescriptor: nil, compilerTaskOptions: nil)
    }

    private static func record(_ descriptor: MTL4ComputePipelineDescriptor, with compiler: any MTL4Compiler) throws(any Error) {
        blackHole(try compiler.makeComputePipelineState(descriptor: descriptor, dynamicLinkingDescriptor: nil, compilerTaskOptions: nil))
    }

    private static func size(of file: URL) throws(any Error) -> Int { try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0 }

    private static func descriptor(of function: String, named name: String, in library: any MTLLibrary) -> MTL4ComputePipelineDescriptor {
        let base = MTL4LibraryFunctionDescriptor()
        (base.library, base.name) = (library, function)
        let specialized = MTL4SpecializedFunctionDescriptor()
        (specialized.functionDescriptor, specialized.specializedName) = (base, name)
        let descriptor = MTL4ComputePipelineDescriptor()
        descriptor.computeFunctionDescriptor = specialized
        let options = MTL4PipelineOptions()
        options.shaderReflection = .bindingInfo
        descriptor.options = options
        return descriptor
    }
}

private let chartPasses = ["chart_scaled_colors": "scale", "viewport_terrain_mapped": "terrain", "viewport_measured": "measure"]

// --- [COMPOSITION] ---------------------------------------------------------------------

internal func registerPipelines() {
    registerMetalWorkload("Pipeline.passTimings", passes: chartPasses) { resolution async throws(RenderingError) in
        let (scaled, relief) = (try resolution.output(), try resolution.output())
        let colors = try defaultVisualizationRamp().stops
        let (scale, slopes) = (ColorScale(0...1, colors: colors).contoured(every: 0.1), ColorScale(0...(.pi / 2), colors: colors))
        let shade = SurfaceShade.hill([(toward: SIMD3(0.5, 0.5, 1), weight: 1)])
        let terrains = try resolution.textures(on: scaled.device, scalarR16Texture)
        let (positions, normals) = (try resolution.output(.rgba32), try resolution.output())
        let (slope, light) = (try resolution.output(.r32), try resolution.output(.r32))
        let level = try levelPlane()
        try await prepareOnGPU(on: scaled.device, label: "Layout") { graph throws(RenderingError) in try graph.optimizeForGPU([scaled, relief] + terrains) }
        return Workload(measuringPasses: true) { step throws(RenderingError) in
            let ground = SurfaceTerrain(terrains[cycling: step], plane: level, cell: .one, rise: 2)
            let surface = try SurfacePicture(points: .positions(positions), normals: normals, camera: ground.overhead())
            return try [
                scale.pass(terrains[cycling: step], into: scaled), .plan(ground.plan(writing: [.positions: positions, .normals: normals])),
                .plan(surface.measured(.angle(from: SIMD3(0, 0, 1)), into: slope)), .plan(surface.measured(.light(shade.light), into: light)),
                slopes.pass(slope, lit: (light, shade.levels), into: relief)
            ]
        } answer: { _, read in
            let (scaled, relief) = (try await read(scaled), try await read(relief))
            return [
                Claim("light of the scaled picture", scaled.light, in: 0.01...1), Claim("detail of the scaled picture", scaled.detail, in: 1e-4...0.5),
                Claim("light of the relief", relief.light, in: 0.01...1), Claim("detail of the relief", relief.detail, in: 1e-6...0.5)
            ]
        }
    }

    ["effect_layer_body", "effect_layer_styles", "viewport_reflected"].forEach { function in
        let configuration = Measurement.current.configuration(tags: ["function": function], timing: [MetalMetrics.archiveBytes, MetalMetrics.libraryBytes])
        Benchmark("Pipeline.compileUncached", configuration: configuration) { (benchmark: Benchmark, compiler: Compiler) in
            blackHole(try await compiler.compile(function, iteration: benchmark.currentIteration))
            benchmark.stopMeasurement()
            benchmark.measurement(MetalMetrics.archiveBytes, compiler.archiveBytes)
            benchmark.measurement(MetalMetrics.libraryBytes, compiler.libraryBytes)
        } setup: {
            try await Compiler(device: Renderer.shared.device, function: function)
        }?.afterMeasuring(Compiler.self) { compiler in
            let pipeline = try await compiler.compile(function, iteration: -1)
            let claims = [
                Claim("textures the pipeline binds", Float(pipeline.reflection?.bindings.count { binding in binding.type == .texture } ?? 0), in: 2...31),
                Claim("bytes of its archive", Float(compiler.archiveBytes), in: 1...(.greatestFiniteMagnitude)),
                Claim("bytes of its library", Float(compiler.libraryBytes), in: 1...(.greatestFiniteMagnitude))
            ]
            try hold(claims, for: "Pipeline.compileUncached", at: 0)
        }
    }
}
