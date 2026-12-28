internal import CustomDump
internal import Fixtures
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import TestSupport
internal import Testing

@testable internal import Effects

// --- [TESTS] ---------------------------------------------------------------------------

struct EffectLibraryTests {
    @Test func everyFunctionAnEffectDrawsWithCompilesForViewsAndTextures() async {
        await #expect(processExitsWith: .success) {
            try await GPU.withoutShaderValidation { gpu in
                let device = gpu.device
                let available = try Set(EffectLibrary.pipelineLibrary(on: device).library.functionNames)
                let passes = EffectLibrary.stitchablePasses
                let names = Set(passes.compactMap { pass in pass.configuration?.shader.function.name })
                expectNoDifference(names.subtracting(available), [])
                let required = WarpFunction.allCases.compactMap(\.textureName) + GlassFunction.allCases.compactMap(\.textureName)
                let kernels = available.intersection(names.lazy.map { name in "image_\(name)" }).union(required)
                async let compiled = EffectLibrary.prepare(Set(kernels.map { .compute($0) }), device: device, format: .rgba8Unorm)
                await EffectLibrary.prewarm(maxConcurrent: device.maximumConcurrentCompilationTaskCount, passes: passes).forEach { failure in Issue.record(failure) }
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
        let pipeline = try await renderer.pipelineLibrary(bundle: EffectLibrary.bundle).pipeline(for: ComputeRequest("field_copy"))
        let input = try #require(pipeline.reflection?.bindings.first { $0.access == .readOnly && $0.type == .texture })
        let key = Pass.Binding.named(input.name)
        let bindings: [Pass.Binding: Pass.Argument] = [.texture(0): .texture(target), key: .texture(source)]
        _ = try await renderer.run([Pass(pipeline: pipeline, bindings: bindings)])
        try target.raster(.rgba8).expect(matches: picture)
        let ambiguous = Pass(pipeline: pipeline, bindings: bindings.merging([.texture(input.index): .texture(source)]) { $1 })
        await #expect(throws: RenderingError.unmet(.argument(key))) { _ = try await renderer.run([ambiguous]) }
    }
}
