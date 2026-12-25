internal import CustomDump
@unsafe @preconcurrency internal import Metal
internal import QuartzCore
internal import TestSupport
internal import Testing

@testable internal import Rendering

// --- [FIXTURES] ------------------------------------------------------------------------

private func layer(on device: any MTLDevice) -> CAMetalLayer {
    let layer = CAMetalLayer()
    layer.device = device
    return layer
}

private func residencySet(on device: any MTLDevice) throws -> any MTLResidencySet { try device.makeResidencySet(descriptor: MTLResidencySetDescriptor()) }

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.metal4) struct ResidencyLedgerTests {

    // --- [QUEUE_SETS]

    @Test func theOldestLayerLeavesAFullQueue() throws {
        let device = try MetalDevice.current
        let ring = try FrameRing(device: device, depth: .double)
        let layers = (ring.residency.activeQueueSetCount...32).map { _ in layer(on: device) }
        try layers.forEach { try ring.residency.attachLayer($0, to: ring.commandQueue) }
        expectNoDifference(ring.residency.activeQueueSetCount, 32)

        ring.residency.detachLayer(layers[0], from: ring.commandQueue)
        expectNoDifference(ring.residency.activeQueueSetCount, 32)
        ring.residency.detachLayer(layers[1], from: ring.commandQueue)
        expectNoDifference(ring.residency.activeQueueSetCount, 31)
    }

    @Test func aFullQueueOfPinnedSetsRefusesOneMore() throws {
        let device = try MetalDevice.current
        let ring = try FrameRing(device: device, depth: .double)
        try (ring.residency.activeQueueSetCount..<32).forEach { _ in try ring.residency.attachSet(residencySet(on: device), to: ring.commandQueue, evictable: false) }
        #expect(throws: RenderingError(.unmet(.capacity(33, limit: 32)))) { try ring.residency.attachLayer(layer(on: device), to: ring.commandQueue) }
    }

    @Test func aSetLeavesTheQueueAfterItsOwner() throws {
        final class Owner {}
        let device = try MetalDevice.current
        let ring = try FrameRing(device: device, depth: .double)
        let owned = ring.residency.activeQueueSetCount + 1
        do {
            let owner = Owner()
            try ring.residency.attachSet(residencySet(on: device), to: ring.commandQueue, owner: owner, evictable: false)
            withExtendedLifetime(owner) { expectNoDifference(ring.residency.activeQueueSetCount, owned) }
        }
        try ring.residency.attachSet(residencySet(on: device), to: ring.commandQueue)
        expectNoDifference(ring.residency.activeQueueSetCount, owned)
    }

    // --- [FRAME_RESOURCES]

    @Test func argumentTablesAreSharedBetweenFramesAndNeverWithinOne() throws {
        let device = try MetalDevice.current
        let texture = try device.makeTexture(width: 16, height: 16)
        var pool = ArgumentTablePool(device: device)
        var residency = RecordingResidency()
        let first = try pool.acquire(residency: &residency, textures: [texture, nil])
        let second = try pool.acquire(residency: &residency, textures: [nil, texture])
        #expect(first !== second)
        pool.reset()
        let recycled = try pool.acquire(residency: &residency, textures: [nil, texture])
        #expect(recycled === first)
    }

    @Test func scratchMemoryAlignsGrowsAndReturnsToItsFirstSlab() throws {
        var arena = ScratchArena(device: try MetalDevice.current, initialCapacity: 4_096)
        let first = try arena.allocate(SIMD4<Float>(1, 2, 3, 4))
        let aligned = try arena.allocate(UInt32(42), alignment: 24)
        expectNoDifference(aligned.gpuAddress % 32, 0)
        #expect(aligned.gpuAddress >= first.gpuAddress + 16)

        let large = try arena.allocate([SIMD4<Float>](repeating: .one, count: 512).span)
        expectNoDifference(large.byteCount, 8_192)
        #expect(large.buffer !== first.buffer)
        expectNoDifference(arena.consumeUnregisteredBuffers().count, 2)
        expectNoDifference(arena.consumeUnregisteredBuffers().count, 0)

        arena.reset()
        let reused = try arena.allocate(SIMD4<Float>(5, 6, 7, 8))
        expectNoDifference(reused.gpuAddress, first.gpuAddress)
        arena.reset()
        let released = arena.trimUnusedSlabs(afterIdleFrames: 2)
        #expect(released.map(ObjectIdentifier.init) == [ObjectIdentifier(large.buffer)])
        #expect(arena.buffers.map(ObjectIdentifier.init) == [ObjectIdentifier(first.buffer)])
    }

    @Test func aCounterHeapReleasedTwiceIsHandedOutOnce() throws {
        let pool = CounterHeapPool(device: try MetalDevice.current, configuration: .init(maxLiveHeaps: 2))
        let kept = try pool.acquire()
        let released = try pool.acquire()
        #expect(throws: RenderingError(.unmet(.capacity(3, limit: 2)))) { _ = try pool.acquire() }
        pool.release(released)
        pool.release(released)
        let recycled = try pool.acquire()
        #expect(recycled === released && recycled !== kept)
        #expect(throws: RenderingError(.unmet(.capacity(3, limit: 2)))) { _ = try pool.acquire() }
    }
}
