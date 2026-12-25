@unsafe @preconcurrency internal import Metal
internal import TestSupport
internal import Testing

@testable internal import Rendering

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.gpu) struct ScratchArenaTests {
    @Test func valuesKeepTheirBytesAsTheArenaGrows() throws {
        var arena = ScratchArena(device: try GPU.current.device, initialCapacity: 64)
        let values = (0..<48).map { index in SIMD4<UInt32>(repeating: index) }
        let slices = try values.map { value in try arena.allocate(value) }
        let slabCount = arena.buffers.count
        try #require(slabCount > 1)
        #expect(slices.map { slice in unsafe slice.buffer.contents().load(fromByteOffset: slice.offset, as: SIMD4<UInt32>.self) } == values)
    }

    @Test(arguments: [(4, 4), (24, 32), (256, 256)] as [(Int, UInt64)]) func aValueStartsAtTheNextPowerOfTwoOfItsAlignment(alignment: Int, multiple: UInt64) throws {
        var arena = ScratchArena(device: try GPU.current.device)
        _ = try arena.allocate(UInt32(0))
        let slice = try arena.allocate(UInt32(0), alignment: alignment)
        #expect(slice.gpuAddress.isMultiple(of: multiple))
    }

    @Test func aFrameWritesOverTheMemoryOfTheLast() throws {
        var arena = ScratchArena(device: try GPU.current.device, initialCapacity: 64)
        let frames = try (0..<2).map { _ in
            arena.reset()
            return try (0..<8).map { index in try arena.allocate(SIMD4<UInt32>(repeating: index)).gpuAddress }
        }
        #expect(frames[1] == frames[0])
    }

    @Test func aNewSlabIsReportedOnce() throws {
        var arena = ScratchArena(device: try GPU.current.device, initialCapacity: 64)
        let reports = try [16, 16, 4_096].map { size in
            let bytes = [UInt8](repeating: 0, count: size)
            _ = try arena.allocate(bytes.span)
            return arena.consumeUnregisteredBuffers().count
        }
        #expect(reports == [1, 0, 1])
    }

    @Test func aSlabNoFrameUsedGoesAndTheOthersStay() throws {
        var arena = ScratchArena(device: try GPU.current.device, initialCapacity: 64)
        let large = [UInt8](repeating: 0, count: 4_096)
        _ = try arena.allocate(UInt32(0))
        _ = try arena.allocate(large.span)
        let slabs = arena.buffers.map(ObjectIdentifier.init)
        try #require(slabs.count == 2)
        arena.reset()
        _ = try arena.allocate(UInt32(0))
        arena.reset()
        let removed = arena.trimUnusedSlabs(afterIdleFrames: 2).map(ObjectIdentifier.init)
        let kept = arena.buffers.map(ObjectIdentifier.init)
        #expect(removed == [slabs[1]])
        #expect(kept == [slabs[0]])
    }
}
