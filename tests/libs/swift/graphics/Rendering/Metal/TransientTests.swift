internal import Fixtures
@unsafe @preconcurrency internal import Metal
internal import Synchronization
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

    kernel void inked(texture2d<float, access::write> picture [[texture(0)]], constant float& ink [[buffer(0)]], uint2 at [[thread_position_in_grid]]) { picture.write(float4(ink), at); }
    """

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.gpu) struct TransientTests {
    enum Route: CaseIterable {
        case inOneProgram
        case intoOneFrame
        case afterOtherWork

        func send(_ pass: Pass, using renderer: Renderer) async throws {
            switch self {
            case .inOneProgram: _ = try await renderer.run([pass])
            case .intoOneFrame: _ = try await renderer.offscreen.submit { graph throws(RenderingError) in try graph.encode(pass) }.completion()
            case .afterOtherWork: _ = try await renderer.run([.awaiting { _, _ in [pass] }])
            }
        }
    }

    @Test(arguments: Route.allCases) func passesShareTheMemoryTheyNameAndNoOther(_ route: Route) async throws {
        let device = try GPU.current.device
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
        try await route.send(program, using: Renderer(device: device))
        #expect(try output.values(UInt8.self, count: 80) == (0..<40).flatMap { _ in [1, 2] })
    }

    @Test func aPictureIsFreeForTheNextPassesOnceItsOwnHaveRun() async throws {
        let device = try GPU.current.device
        let library = try await PipelineLibrary.compiled(from: shaders, on: device)
        let outputs = try (0..<3).map { _ in try device.output(.rgba16, 4, 4) }
        let lent = Mutex<[ObjectIdentifier]>([])
        let program = outputs.enumerated().map { index, output in
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: 4, height: 4, mipmapped: false)
            (descriptor.storageMode, descriptor.usage) = (.private, [.shaderRead, .shaderWrite])
            return Pass.transient(descriptor) { picture in
                lent.withLock { $0.append(ObjectIdentifier(picture)) }
                return [Pass("inked", bindings: [.texture(0): .texture(picture), .buffer(0): .value(Float(index))], library: .pipeline(library)), Pass.copy(from: picture, to: output)]
            }
        }
        _ = try await FrameRing.alone(on: device).submit { graph throws(RenderingError) in try graph.encode(program) }.completion()
        #expect(lent.withLock { Set($0).count } == 1)
        #expect(try outputs.map { output in try Set(output.raster(.rgba16).values) } == (0..<3).map { index in [SIMD4(repeating: Float16(index))] })
    }
}
