internal import Fixtures
@unsafe @preconcurrency internal import Metal
internal import TestSupport
internal import Testing

@testable internal import Rendering

// --- [FIXTURES] ------------------------------------------------------------------------

private let shaders = """
    #include <metal_stdlib>
    using namespace metal;

    kernel void inked(texture2d<float, access::write> output [[texture(0)]], constant float2& ink [[buffer(0)]], uint2 at [[thread_position_in_grid]]) { output.write(float4(ink, 0, 1), at); }

    kernel void scaled(
        texture2d<float, access::write> output [[texture(0)]], texture2d<float, access::read> input [[texture(1)]], constant float& gain [[buffer(0)]], uint2 at [[thread_position_in_grid]]) {
        output.write(input.read(at) * gain, at);
    }
    """

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.gpu) struct RendererTests {
    @Test func aBindingTheShaderDeclaresOtherwiseIsRefusedBeforeAnyCommand() async throws {
        let device = try GPU.current.device
        let renderer = try Renderer(device: device)
        let (output, input) = (try device.output(.rgba8, 4, 4), try device.output(.rgba8, 4, 4))
        let library = try await PipelineLibrary.compiled(from: shaders, on: device)
        func submitted(_ buffers: [Pass.Binding: Pass.Argument], reading input: any MTLTexture) async throws {
            let textures: [Pass.Binding: Pass.Argument] = [.texture(0): .texture(output), .texture(1): .texture(input)]
            _ = try await renderer.run([Pass("scaled", bindings: textures.merging(buffers) { $1 }, library: .pipeline(library))])
        }
        await #expect(throws: RenderingError.unmet(.binding(name: "gain", index: 0))) { try await submitted([:], reading: input) }
        await #expect(throws: RenderingError.unmet(.argument(.buffer(5)))) { try await submitted([.buffer(0): .value(Float(2)), .buffer(5): .value(Float(2))], reading: input) }
        await #expect(throws: RenderingError.unmet(.disjointStorage)) { try await submitted([.buffer(0): .value(Float(2))], reading: output) }
    }

    @Test func aBarrierBehindTheFragmentsOfItsOwnPassIsRefused() async throws {
        let device = try GPU.current.device
        let ring = try FrameRing(device: device)
        let target = try device.output(.rgba8, 16, 16)
        await #expect(throws: RenderingError.unmet(.encoderStages([.vertex, .object, .mesh]))) {
            try await ring.submit { graph throws(RenderingError) in
                try graph.renderPass(descriptor: .color(target, load: .dontCare)) { pass throws(RenderingError) in try pass.barrier(afterEncoderStages: .fragment, beforeEncoderStages: .fragment) }
            }
        }
    }

    // --- [TIMING]

    @Test func aMeasuredProgramStatesATimeForEachOfItsPassesInOrder() async throws {
        let device = try GPU.current.device
        let (flat, brighter) = (try device.output(.rgba16, 2_048, 2_048), try device.output(.rgba16, 2_048, 2_048))
        let library = try await PipelineLibrary.compiled(from: shaders, on: device)
        let passes = [
            Pass("inked", bindings: [.texture(0): .texture(flat), .buffer(0): .value(SIMD2<Float>(1, 0))], library: .pipeline(library)),
            Pass("scaled", bindings: [.texture(0): .texture(brighter), .texture(1): .texture(flat), .buffer(0): .value(Float(2))], library: .pipeline(library))
        ]
        let metrics = try await Renderer.shared(for: device).run(passes, measurePasses: true)
        #expect(metrics.passTimings.map(\.label) == ["inked", "scaled"])
        #expect(metrics.passTimings.compactMap(\.duration).count { $0 > .zero } == 2)
    }

    @Test func aCounterHeapGivenBackTwiceIsLentOnce() throws {
        let pool = CounterHeapPool(device: try GPU.current.device, configuration: .init(maxLiveHeaps: 1))
        let heap = try pool.acquire()
        pool.release(heap)
        pool.release(heap)
        let again = try pool.acquire()
        #expect(again === heap)
        #expect(throws: RenderingError.unmet(.capacity(2, limit: 1))) { try pool.acquire() }
    }
}
