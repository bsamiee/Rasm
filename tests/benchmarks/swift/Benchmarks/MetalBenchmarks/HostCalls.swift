internal import BenchmarkSupport
internal import Effects
internal import Fixtures
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import Synchronization
internal import Vector
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

private final class Specializations: Sendable {
    let library: PipelineLibrary
    let ordinal = Atomic<Int>(0)

    init() throws(RenderingError) { library = try PipelineLibrary(device: Stage.defaultDevice, bundle: EffectLibrary.bundle) }
}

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

    let kernels: KeyValuePairs<String, (buffers: [Int], textures: [Int])> = ["effect_layer_body": ([0, 1], []), "effect_layer_styles": ([0, 1], []), "viewport_reflected": ([0], [5, 6])]
    kernels.forEach { function, slots in
        @Sendable func reflects(_ pipeline: any MTLComputePipelineState) -> Bool {
            let bindings = pipeline.reflection?.bindings ?? []
            func includes(_ type: MTLBindingType, _ index: Int, _ access: MTLBindingAccess) -> Bool {
                bindings.contains { binding in binding.type == type && binding.index == index && binding.access == access }
            }
            return includes(.texture, 0, .writeOnly) && slots.buffers.allSatisfy { includes(.buffer, $0, .readOnly) } && slots.textures.allSatisfy { includes(.texture, $0, .readOnly) }
        }
        BenchmarkCase(
            "PipelineLibrary", function, 1, "pipelines", moves: [.timed], input: { _ in try Specializations() },
            run: .asynchronous { input in
                let (stated, named, descriptor) = (MTL4LibraryFunctionDescriptor(), MTL4SpecializedFunctionDescriptor(), MTL4ComputePipelineDescriptor())
                let number = input.ordinal.wrappingAdd(1, ordering: .relaxed).oldValue
                (stated.library, stated.name) = (input.library.library, function)
                (named.functionDescriptor, named.specializedName) = (stated, "\(function)_\(number)")
                descriptor.computeFunctionDescriptor = named
                return try await input.library.pipeline(from: descriptor, label: function)
            }
        ) { _, pipeline in reflects(pipeline) }.register()
        BenchmarkCase(
            "PipelineLibrary", "lookup-\(function)", 1, "pipelines", moves: [.timed],
            input: { _ -> (library: PipelineLibrary, request: ComputeRequest, prepared: any MTLComputePipelineState) in
                let library = try PipelineLibrary(device: Stage.defaultDevice, bundle: EffectLibrary.bundle)
                let request = ComputeRequest(function)
                return (library, request, try await library.pipeline(for: request))
            }, run: .asynchronous { input in try await input.library.pipeline(for: input.request) }
        ) { input, pipeline in pipeline === input.prepared && reflects(pipeline) }.register()
    }
}
