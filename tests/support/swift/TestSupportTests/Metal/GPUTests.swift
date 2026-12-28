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
        kernel void doubled(device const float *input [[buffer(0)]], device float *output [[buffer(1)]], texture2d<float, access::write> image [[texture(0)]], uint2 at [[thread_position_in_grid]]) {
            if (at.y == 0) { output[at.x] = input[at.x] * 2; }
            image.write(float4(at.x, at.y, 0, 1), at);
        }
        """

    @Test func texelsKeepTheirPlaceAtAnOddWidth() throws {
        let device = try GPU.current.device
        let texel = { (x: Int, y: Int) in SIMD4(UInt8(x), UInt8(y), 7, 255) }
        #expect(try device.texture(.rgba8, 5, 3, texel).raster(.rgba8) == Raster(width: 5, height: 3, texel))
        #expect(throws: AllocationError.unreadable(.rgba8Unorm, as: .rgba32Float, storage: .shared)) { try device.texture(.rgba8, 5, 3, texel).raster(.rgba32) }
    }

    @Test func aDispatchLeavesWhatNoThreadWroteAsNaN() async throws {
        let gpu = try GPU.current
        let library = try await gpu.device.makeLibrary(source: Self.source, options: nil)
        let output = try gpu.device.output(of: Float.self, count: 6)
        let image = try gpu.device.output(.rgba32, 5, 3)
        try await gpu.dispatch("doubled", in: library, over: MTLSize(width: 4, height: 2, depth: 1), buffers: [gpu.device.buffer([Float(1), 2, 3, 4]), output], textures: [image])
        let numbers = try output.values(Float.self, count: 6)
        let pixels = try image.raster(.rgba32)
        let written: SIMD4<Float> = [3, 1, 0, 1]
        expectNoDifference(numbers.map { number in number.isNaN ? nil : number }, [2, 4, 6, 8, nil, nil])
        #expect(pixels.map(\.x.isNaN) == Raster(width: 5, height: 3) { x, y in x == 4 || y == 2 })
        #expect(pixels[3, 1] == written)
    }

    @Test func aWriteJustPastAnOutputMakesItUnreadable() async throws {
        let gpu = try GPU.current
        let library = try await gpu.device.makeLibrary(source: Self.source, options: nil)
        let output = try gpu.device.output(of: Float.self, count: 3)
        try await gpu.dispatch(
            "doubled", in: library, over: MTLSize(width: 4, height: 1, depth: 1), buffers: [gpu.device.buffer([Float(1), 2, 3, 4]), output], textures: [gpu.device.output(.rgba32, 4, 1)])
        #expect(throws: AllocationError.overrun(bytesPastEnd: 0)) { try output.values(Float.self, count: 3) }
    }

    @Test func aWriteFarPastAnOutputEndsItsProcess() async {
        await #expect(processExitsWith: .signal(SIGABRT)) {
            try await GPU.provide(.metal4) { gpu in
                let library = try await gpu.device.makeLibrary(source: GPUTests.source, options: nil)
                let (input, output) = try (gpu.device.buffer([Float](repeating: 1, count: 1_024)), gpu.device.output(of: Float.self, count: 3, margin: 0))
                try await gpu.dispatch("doubled", in: library, over: MTLSize(width: 1_024, height: 1, depth: 1), buffers: [input, output], textures: [gpu.device.output(.rgba32, 1_024, 1)])
            }
        }
    }
}
