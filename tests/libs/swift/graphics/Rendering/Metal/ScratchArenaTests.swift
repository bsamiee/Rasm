@unsafe @preconcurrency internal import Metal
internal import TestSupport
internal import Testing

@testable internal import Rendering

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.gpu) struct ScratchArenaTests {
    @Test func valuesKeepTheirBytesAsTheArenaGrows() throws {
        var arena = ScratchArena(device: try GPU.current.device, configuration: .init(initialCapacity: 64))
        let values = (0..<48).map { index in SIMD4<UInt32>(repeating: index) }
        let slices = try values.map { value in try arena.allocate(value) }
        let slabCount = arena.buffers.count
        try #require(slabCount > 1)
        #expect(slices.map { slice in unsafe slice.buffer.contents().load(fromByteOffset: slice.offset, as: SIMD4<UInt32>.self) } == values)
    }

    @Test(arguments: [(24, 32), (256, 256)] as [(Int, UInt64)]) func aValueStartsAtTheNextPowerOfTwoOfItsAlignment(alignment: Int, multiple: UInt64) throws {
        var arena = ScratchArena(device: try GPU.current.device)
        _ = try arena.allocate(UInt32(0))
        let slice = try arena.allocate(UInt32(0), alignment: alignment)
        #expect(slice.gpuAddress.isMultiple(of: multiple))
    }
}
