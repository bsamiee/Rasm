internal import CustomDump
internal import Darwin
internal import Fixtures
internal import Metal
internal import TestSupport
internal import Testing

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.gpu) struct GPUTests {
    fileprivate static let source = """
        #include <metal_stdlib>
        using namespace metal;
        kernel void doubled(device const float *input [[buffer(0)]], device float *output [[buffer(1)]], texture2d<float, access::write> image [[texture(0)]],
                            uint2 at [[thread_position_in_grid]], uint2 grid [[threads_per_grid]]) {
            uint index = at.y * grid.x + at.x;
            output[index] = input[index] * 2;
            image.write(float4(at.x, at.y, 0, 1), at);
        }
        """

    private static let library = Task.immediate { try await GPU.current.device.makeLibrary(source: source, options: nil) }

    @Test func texelsKeepTheirPlaceAtAnOddWidth() throws {
        let device = try GPU.current.device
        let texel = { (x: Int, y: Int) in SIMD4(UInt8(x), UInt8(y), 7, 255) }
        let texture = try device.texture(.rgba8, 5, 3, texel)
        #expect(try texture.raster(.rgba8) == Raster(width: 5, height: 3, texel))
        #expect(throws: AllocationError.unreadable(.rgba8Unorm, as: .rgba32Float, storage: .shared)) { try texture.raster(.rgba32) }
        #expect(throws: AllocationError.mipLevel(1, count: 1)) { try texture.raster(.rgba8, level: 1) }
    }

    @Test func aDispatchLeavesWhatNoThreadWroteAsNaN() async throws {
        let gpu = try GPU.current
        let library = try await Self.library.value
        let output = try gpu.device.output(of: Float.self, count: 10)
        let image = try gpu.device.output(.rgba32, 5, 3)
        try await gpu.dispatch("doubled", in: library, over: MTLSize(width: 4, height: 2, depth: 1), buffers: [gpu.device.buffer([Float(1), 2, 3, 4, 5, 6, 7, 8]), output], textures: [image])
        let numbers = try output.values(Float.self, count: 10)
        let pixels = try image.raster(.rgba32)
        let written: SIMD4<Float> = [3, 1, 0, 1]
        expectNoDifference(Array(numbers.prefix(8)), [2, 4, 6, 8, 10, 12, 14, 16])
        #expect(numbers.indices.filter { numbers[$0].isNaN } == [8, 9])
        #expect(pixels.map(\.x.isNaN) == Raster(width: 5, height: 3) { x, y in x == 4 || y == 2 })
        #expect(pixels[3, 1] == written)
    }

    @Test func aWriteJustPastAnOutputMakesItUnreadable() async throws {
        let gpu = try GPU.current
        let library = try await Self.library.value
        let output = try gpu.device.output(of: Float.self, count: 3)
        try await gpu.dispatch(
            "doubled", in: library, over: MTLSize(width: 4, height: 1, depth: 1), buffers: [gpu.device.buffer([Float(1), 2, 3, 4]), output], textures: [gpu.device.output(.rgba32, 4, 1)])
        #expect(throws: AllocationError.overrun(bytesPastEnd: 0)) { try output.values(Float.self, count: 3) }
        let short = try gpu.device.buffer([Float(1), 2, 3])
        #expect(throws: AllocationError.bufferSize(count: 4, stride: 4, available: 12)) { try short.values(Float.self, count: 4) }
    }

    @Test func aWriteFarPastAnOutputEndsItsProcess() async throws {
        let failure = try await #require(processExitsWith: .signal(SIGABRT), observing: [\.standardErrorContent]) {
            try await GPU.provide(.metal4) { gpu in
                let library = try await gpu.device.makeLibrary(source: GPUTests.source, options: nil)
                let (input, output) = try (gpu.device.buffer([Float](repeating: 1, count: 1_024)), gpu.device.output(of: Float.self, count: 3, margin: 0))
                try await gpu.dispatch("doubled", in: library, over: MTLSize(width: 1_024, height: 1, depth: 1), buffers: [input, output], textures: [gpu.device.output(.rgba32, 1_024, 1)])
            }
        }
        try await GPU.current.recoverAfterChildExit()
        let diagnostic = String(decoding: failure.standardErrorContent, as: UTF8.self)
        #expect(diagnostic.contains("doubled"))
        #expect(diagnostic.lowercased().contains("buffer"))
    }
}
