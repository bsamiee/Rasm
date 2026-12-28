internal import Concurrency
internal import CustomDump
internal import Fixtures
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import SwiftUI
internal import TestSupport
internal import Testing

@testable internal import Effects

// --- [FIXTURES] ------------------------------------------------------------------------

private let copying = """
    #include <metal_stdlib>
    [[kernel]] void picture_copy(metal::texture2d<float, metal::access::write> output [[texture(0)]],
        metal::texture2d<float, metal::access::read> input [[texture(1)]],
        const uint2 at [[thread_position_in_grid]]) {
        output.write(input.read(at), at);
    }
    """

// --- [TESTS] ---------------------------------------------------------------------------

struct EffectLibraryTests {
    @Test func everyFunctionAnEffectDrawsWithCompilesForViewsAndTextures() async {
        await #expect(processExitsWith: .success) {
            try await GPU.withoutShaderValidation { gpu in
                let device = gpu.device
                let library = try EffectLibrary.pipelineLibrary(on: device).library
                let views = library.functionNames.filter { name in library.makeFunction(name: name)?.functionType == .visible }
                let kernels = library.functionNames.filter { name in library.makeFunction(name: name)?.functionType == .kernel && library.functionNames.contains("\(name)_view") }
                #expect(!views.isEmpty && !kernels.isEmpty)
                async let compiled = EffectLibrary.prepare(Set(kernels.map { .compute($0) }), device: device, format: .rgba8Unorm)
                let refused = await views.concurrentMap(maxConcurrent: device.maximumConcurrentCompilationTaskCount) { name -> String? in
                    let shader = Shader(function: ShaderFunction(library: .bundle(EffectLibrary.bundle.resources), name: name), arguments: [])
                    let forms: [InlinePass] = [.color(shader), .layer(shader, maxSampleOffset: .zero), .distortion(shader, maxSampleOffset: .zero)]
                    let failures = await forms.concurrentMap(maxConcurrent: 1) { form in await EffectLibrary.prewarm(passes: [form], maxConcurrent: 1).isEmpty }
                    return failures.contains(true) ? nil : name
                }
                expectNoDifference(refused.compactMap(\.self), [])
                _ = try await compiled
            }
        }
    }

    @Test(.gpu) func aKernelWithAnOptionalOutputCoversTheOneItGetsAndRefusesATextureNamedTwice() async throws {
        let device = try GPU.current.device
        let renderer = try Renderer.shared(for: device)
        let picture = Raster<SIMD4<UInt8>>(width: 5, height: 3) { x, y in SIMD4(UInt8(17 + 36 * x), UInt8(23 + 71 * y), 101, 255) }
        let source = try device.texture(.rgba8, picture.width, picture.height) { x, y in picture[x, y] }
        let target = try device.output(.rgba8, picture.width, picture.height)
        let library = try PipelineLibrary(device: device, library: await device.makeLibrary(source: copying, options: nil))
        let pipeline = try await library.pipeline(for: ComputeRequest("picture_copy"))
        let input = try #require(pipeline.reflection?.bindings.first { $0.access == .readOnly && $0.type == .texture })
        let key = Pass.Binding.named(input.name)
        let bindings: [Pass.Binding: Pass.Argument] = [.texture(0): .texture(target), key: .texture(source)]
        _ = try await renderer.run([Pass(pipeline: pipeline, bindings: bindings)])
        try target.raster(.rgba8).expect(matches: picture)
        let ambiguous = Pass(pipeline: pipeline, bindings: bindings.merging([.texture(input.index): .texture(source)]) { $1 })
        await #expect(throws: RenderingError.unmet(.argument(key))) { _ = try await renderer.run([ambiguous]) }
    }
}
