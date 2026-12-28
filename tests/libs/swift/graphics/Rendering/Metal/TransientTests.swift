internal import Fixtures
@unsafe @preconcurrency internal import Metal
internal import TestSupport
internal import Testing

@testable internal import Rendering

// --- [FIXTURES] ------------------------------------------------------------------------

private let shaders = """
    #include <metal_stdlib>
    using namespace metal;

    kernel void joined(device const uchar* first [[buffer(0)]], device const uchar* second [[buffer(1)]], device uchar* output [[buffer(2)]], uint at [[thread_position_in_grid]]) {
        output[2 * at] = first[at];
        output[2 * at + 1] = second[at];
    }
    """

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.gpu) struct TransientTests {
    @Test(arguments: [false, true]) func passesShareTheMemoryTheyNameAndNoOther(inAFrame: Bool) async throws {
        let device = try GPU.current.device
        let renderer = try Renderer(device: device)
        let library = try await PipelineLibrary.compiled(from: shaders, on: device)
        let output = try device.output(of: UInt8.self, count: 80)
        let program = Pass.transient(bytes: 40) { first in
            Pass.transient(bytes: 40) { second in
                Pass.fill(first, range: 0..<40, value: 1)
                Pass.fill(second, range: 0..<40, value: 2)
                Pass(
                    "joined", bindings: [.buffer(0): .buffer(first), .buffer(1): .buffer(second), .buffer(2): .buffer(output)], library: .pipeline(library),
                    grid: .threads(MTLSize(width: 40, height: 1, depth: 1)))
            }
        }
        _ = try await inAFrame ? renderer.offscreen.submit { graph throws(RenderingError) in try graph.encode(program) }.completion() : renderer.run([program])
        #expect(try output.values(UInt8.self, count: 80) == (0..<40).flatMap { _ in [1, 2] })
    }
}
