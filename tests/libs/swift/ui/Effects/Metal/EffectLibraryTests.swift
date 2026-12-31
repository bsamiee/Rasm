internal import AsyncAlgorithms
internal import Concurrency
internal import CustomDump
internal import EffectsLayout
internal import Fixtures
internal import Imaging
internal import ImagingLayout
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import ShadingLayout
internal import SwiftUI
internal import TestSupport
internal import Testing
internal import Vector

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
    @Test(.gpu) func aLayerOutlineBecomesAPageHeightOnTheLibrariesThatPreparedIt() async throws {
        let device = try GPU.current.device
        let renderer = try Renderer(device: device)
        let ring = renderer.offscreen
        let effects = try renderer.pipelineLibrary(bundle: EffectLibrary.bundle)
        let imaging = try renderer.pipelineLibrary(bundle: .imaging)
        let vector = try renderer.pipelineLibrary(bundle: VectorScene.shaders)
        let source = try device.texture(.rgba16, 32, 16) { x, _ in x < 16 ? .zero : SIMD4<Float16>(0, 0, 0, 1) }
        let picture = try device.output(.rgba16, source.width, source.height)
        let heights = try device.output(.rgba16, source.width, source.height)
        let frame = EffectFrame(covering: picture, context: EffectContext(destination: .sRGB))
        let body = LayerBody(
            outline: .content, surface: nil,
            styles: [.shadow(.light(SIMD4(0, 0, 0, 1)), radius: 4, offset: CGSize(width: -4, height: 0), opacity: 1), .stroke(RegionLine(thickness: 2), color: .light(SIMD4(1, 1, 1, 1)))])
        let layer = unsafe Pass.Plan(
            effect_layer_plan, reading: [effect_layer_role.layer: .texture(source)], writing: [effect_layer_role.picture: .texture(picture)], library: EffectLibrary.planLibrary
        ) { arena in
            unsafe effect_layer_drawing(
                layer: body.lowered(in: frame, storing: picture.pixelFormat, by: arena).layer, finish: nil, margin: frame.margin,
                size: packed_float2(x: Float(frame.bounds.width), y: Float(frame.bounds.height)), encoding: frame.context.destination.displayEncoding, reads: UInt32(frame.reads()), across: .clamp,
                down: .clamp)
        }
        let relief = ComputeRequest("vector_page_heights")
        let passes = [Pass.plan(layer), Pass(relief, bindings: Pass.bindings([heights, picture]), library: EffectLibrary.planLibrary)]
        try await renderer.prepare(passes, on: ring)
        let distance = ComputeRequest("imaging_distance_field", constants: [Int(imaging_distance_constant_antialiased): .bool(true), Int(imaging_distance_constant_covered): .bool(false)])
        let owners = [
            (effects, ComputeRequest("effect_layer_styles")), (imaging, ComputeRequest("imaging_present_convert")), (imaging, ComputeRequest("imaging_downsample")), (imaging, distance),
            (vector, relief)
        ]
        let prepared = try owners.map { library, request in (request, try library.prepared(request)) }
        let draw = Pass.recorded("Layer outline", filling: heights) { graph throws(RenderingError) in
            let owner = try graph.renderer
            #expect(owner === renderer)
            try graph.encode(passes, using: imaging)
            let current = try prepared.map { request, _ throws(RenderingError) -> any MTLComputePipelineState in
                try EffectLibrary.computePipeline(request.function, renderer: owner, constants: request.constants)
            }
            #expect(zip(current, prepared).allSatisfy { current, prepared in current === prepared.1 })
        }
        let ticket: GPUSubmission? =
            switch try renderer.trySubmit([draw], on: ring, bundle: VectorScene.shaders) {
            case .submitted(let submission): submission
            case .skipped, .mustWait: nil
            }
        _ = try await #require(ticket, "The prepared drawing could not be submitted immediately on its unused ring").completion()
        let ink = try picture.raster(.rgba16)
        let page = try heights.raster(.rgba16)
        #expect(ink[0, 8].w < 0.01)
        #expect(ink[11, 8].w > ink[0, 8].w)
        #expect(ink[12, 8].w > ink[11, 8].w)
        #expect(ink[15, 8].x > 0.95)
        #expect(ink[24, 8].w == 1)
        #expect(abs(page[15, 8].x - 16) < 0.05)
        #expect(abs(page[24, 8].x) < 0.01)
    }

    @Test(.gpu, .temporaryFolder) func everyFunctionAnEffectDrawsWithCompilesForViewsAndTextures() async throws {
        let folder = try TemporaryFolder.current.url
        await #expect(processExitsWith: .success, capturing: [folder]) {
            try await ExitTest.current?.withoutShaderValidation { gpu in
                let renderer = try Renderer(device: gpu.device, pipelineArchive: folder)
                let pipelines = try renderer.pipelineLibrary(bundle: EffectLibrary.bundle)
                let library = pipelines.library
                let functions = Dictionary(grouping: library.functionNames) { name in library.makeFunction(name: name)?.functionType }
                let views = functions[.visible, default: []].filter { !$0.hasPrefix("layout_") }.sorted()
                let kernels = Set(functions[.kernel, default: []]).intersection(views.map { $0.replacing(/_view(?=_varied$|$)/, with: "") }).sorted()
                #expect(!views.isEmpty)
                #expect(!kernels.isEmpty)
                async let compiled: Void = kernels.async.forEach { name async throws(RenderingError) in
                    try RenderingError.checkCancellation()
                    _ = try await pipelines.pipeline(for: ComputeRequest(name))
                }
                let refused = await Array(
                    views.async.filter { name in
                        let shader = Shader(function: ShaderFunction(library: EffectLibrary.shaderLibrary, name: name), arguments: [])
                        let forms: [InlinePass] = [.color(shader), .layer(shader, maxSampleOffset: .zero), .distortion(shader, maxSampleOffset: .zero)]
                        return !(await forms.async.contains { await EffectLibrary.prewarm(passes: [$0]).isEmpty })
                    })
                expectNoDifference(refused, [])
                try await compiled
                try await renderer.flushPipelineArchive()
            }
        }
    }

    @Test(.gpu) func preparingNamesEachPassThatCannotDrawInTheOrderOfTheChain() async {
        let missing = Shader(function: ShaderFunction(library: EffectLibrary.shaderLibrary, name: "effect_missing_view"), arguments: [])
        let failures = await EffectLibrary.prewarm(passes: [.disabled, .unsupported(.samplingExtent), .gaussianBlur(radius: 4), .awaitingField("grain"), .color(missing)])
        expectNoDifference(failures.prefix(2), [.samplingExtent, .unmet(.measuredField("grain"))])
        #expect(failures.count == 3)
        let failed: String? =
            switch failures.last {
            case .pipelineCompilationFailed(let name, _): name
            default: nil
            }
        #expect(failed == "effect_missing_view")
    }

    @Test(.gpu) func aKernelWithAnOptionalOutputCoversTheOneItGetsAndRefusesATextureNamedTwice() async throws {
        let device = try GPU.current.device
        let renderer = try Renderer.shared(for: device)
        let picture = Raster<SIMD4<UInt8>>(width: 5, height: 3) { x, y in SIMD4(UInt8(17 + 36 * x), UInt8(23 + 71 * y), 101, 255) }
        let source = try device.texture(.rgba8, picture)
        let target = try device.output(.rgba8, picture.width, picture.height)
        let library = try PipelineLibrary(device: device, library: await device.makeLibrary(source: copying, options: nil))
        let pipeline = try await library.pipeline(for: ComputeRequest("picture_copy"))
        let input = try #require(pipeline.reflection?.bindings.first { $0.access == .readOnly && $0.type == .texture })
        let key = Pass.Binding.named(input.name)
        let bindings: [Pass.Binding: Pass.Argument] = [.texture(0): .texture(target), key: .texture(source)]
        _ = try await renderer.run([Pass(pipeline: pipeline, bindings: bindings)])
        try target.raster(.rgba8).expect(matches: picture)
        let ambiguous = Pass(pipeline: pipeline, bindings: bindings.merging([.texture(input.index): .texture(source)]) { _, new in new })
        await #expect(throws: RenderingError.unmet(.argument(key))) { _ = try await renderer.run([ambiguous]) }
    }
}
