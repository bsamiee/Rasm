internal import Fixtures
@unsafe @preconcurrency internal import Metal
internal import TestSupport
internal import Testing

@testable internal import Rendering

// --- [FIXTURES] ------------------------------------------------------------------------

private let shader = """
    #include <metal_stdlib>
    using namespace metal;

    kernel void joined(device const uchar* first [[buffer(0)]], device const uchar* second [[buffer(1)]], device uchar* output [[buffer(2)]], uint at [[thread_position_in_grid]]) {
        output[2 * at] = first[at];
        output[2 * at + 1] = second[at];
    }
    """

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.gpu) struct TransientTests {
    enum Route: CaseIterable {
        case inOneProgram
        case passByPassIntoOneFrame
        case partlyKnownAfterOtherWork

        func send(_ passes: [Pass], using renderer: Renderer) async throws {
            switch self {
            case .inOneProgram: _ = try await renderer.run(passes)
            case .passByPassIntoOneFrame:
                _ = try await renderer.offscreen.submit { graph throws(RenderingError) in _ = try passes.map { pass throws(RenderingError) in try graph.encode(pass) } }.completion()
            case .partlyKnownAfterOtherWork: _ = try await renderer.run([passes[0], .awaiting { _, _ in Array(passes.dropFirst()) }])
            }
        }
    }

    @Test(arguments: Route.allCases) func passesShareTheMemoryTheyNameAndNoOther(_ route: Route) async throws {
        let device = try GPU.current.device
        let library = try await PipelineLibrary.compiled(from: shader, on: device)
        let (first, second) = (Pass.Transient(bytes: 40), Pass.Transient(bytes: 40))
        let output = try device.output(of: UInt8.self, count: 80)
        let joined = Pass(
            "joined", bindings: [.buffer(0): .transient(first), .buffer(1): .transient(second), .buffer(2): .buffer(output)], library: .pipeline(library),
            grid: .threads(MTLSize(width: 40, height: 1, depth: 1)))
        try await route.send([.fill(first, value: 1), .fill(second, value: 2), joined], using: Renderer(device: device))
        #expect(try output.values(UInt8.self, count: 80) == (0..<40).flatMap { _ in [1, 2] })
    }
}
