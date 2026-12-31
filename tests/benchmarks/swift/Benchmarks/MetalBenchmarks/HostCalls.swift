internal import BenchmarkSupport
internal import Effects
internal import Fixtures
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import Vector
internal import simd

// --- [BENCHMARKS] ----------------------------------------------------------------------

func registerHostCalls() {
    BenchmarkCase("VectorDrawing", "overlapping", 1_024, "shapes", moves: [.instructions, .counted], input: { count in discs(count) }, run: .synchronous { nodes in try VectorDrawing(nodes) }) {
        nodes, drawing in
        let (same, moved) = (try VectorDrawing(nodes, after: drawing), try VectorDrawing(discs(nodes.count, moved: 0.25), after: drawing))
        return drawing.nodeCount == nodes.count && same.changed.isEmpty && !moved.changed.isEmpty
    }.register()

    let size = Stage.fullHD
    let samplings: KeyValuePairs<String, (sampling: SurfaceLumaSensor.Sampling, tolerance: Double)> = ["bounded": (.bounded, 0.03), "exact": (.exact, 0.002)]
    samplings.forEach { name, row in
        BenchmarkCase(
            "SurfaceLumaSensor", name, size.x * size.y, "pixels", moves: [.timed],
            input: { _ in
                let stage = try await Stage(size, showing: .photograph)
                return (stage: stage, sensor: try SurfaceLumaSensor(device: stage.device))
            }, run: .asynchronous { input in try await input.sensor.measureLuminance(of: input.stage.photograph(at: 0), sampling: row.sampling) }
        ) { input, luminance in
            let picture = try await input.stage.renderer.reading(input.stage.photograph(at: 0))
            let light = picture.values.reduce(0.0) { total, texel in total + Double(simd_dot(SIMD4<Float>(texel), SIMD4(0.2126, 0.7152, 0.0722, 0))) }
            return luminance.map { found in abs(found - light / Double(picture.values.count)) < row.tolerance } ?? false
        }.register()
    }

    ["effect_layer_body", "effect_layer_styles", "viewport_reflected"].forEach { function in
        BenchmarkCase<PipelineLibrary, any MTLComputePipelineState>(
            "PipelineLibrary", function, 1, "pipelines", moves: [.timed], input: { _ in try PipelineLibrary(device: Renderer.shared.device, bundle: EffectLibrary.bundle) },
            run: .asynchronous { library in
                let (stated, named, descriptor) = (MTL4LibraryFunctionDescriptor(), MTL4SpecializedFunctionDescriptor(), MTL4ComputePipelineDescriptor())
                (stated.library, stated.name) = (library.library, function)
                (named.functionDescriptor, named.specializedName) = (stated, "\(function)_\(UInt64.random(in: .min ... .max))")
                descriptor.computeFunctionDescriptor = named
                return try await library.pipeline(from: descriptor, label: function)
            }
        ) { _, pipeline in pipeline.reflection?.bindings.contains { binding in binding.type == .texture } ?? false }.register()
    }
}
