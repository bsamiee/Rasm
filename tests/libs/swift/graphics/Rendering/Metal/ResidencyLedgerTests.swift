internal import Fixtures
internal import Foundation
@unsafe @preconcurrency internal import Metal
internal import QuartzCore
internal import TestSupport
internal import Testing

@testable internal import Rendering

// --- [FIXTURES] ------------------------------------------------------------------------

extension MTLDevice { fileprivate func residencySets(_ count: Int) throws -> [any MTLResidencySet] { try (0..<count).map { _ in try makeResidencySet(descriptor: MTLResidencySetDescriptor()) } } }

extension ResidencyLedger {
    fileprivate var freePlaces: Int { Self.maximumQueueResidencySets - activeQueueSetCount }

    fileprivate func attached(among sets: [any MTLResidencySet], on queue: any MTL4CommandQueue) -> [Int] {
        sets.indices.filter { index in
            let count = activeQueueSetCount
            detachSet(sets[index], from: queue)
            return activeQueueSetCount < count
        }
    }
}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.gpu) struct ResidencyLedgerTests {
    @Test func aFrameHoldsATextureAndItsViewsOnceAndTileMemoryNever() throws {
        let device = try GPU.current.device
        let texture = try device.output(.rgba8, 16, 16)
        let view = try #require(texture.makeTextureView(pixelFormat: .rgba8Unorm_srgb))
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: 16, height: 16, mipmapped: false)
        (descriptor.storageMode, descriptor.usage) = (.memoryless, .renderTarget)
        let tile = try #require(device.makeTexture(descriptor: descriptor))
        var recording = RecordingResidency()
        recording.retain([view, texture, texture, tile])
        let retentions = recording.finalize()
        #expect(retentions.allocations.map(ObjectIdentifier.init) == [ObjectIdentifier(texture)])
        #expect(retentions.memorylessTextures.map(ObjectIdentifier.init) == [ObjectIdentifier(tile)])
    }

    @Test func aFullQueueGivesUpTheSetUsedLongestAgo() throws {
        let queue = try GPU.current.queue
        let ledger = try ResidencyLedger(device: queue.device, queue: queue)
        let places = ledger.freePlaces
        let sets = try queue.device.residencySets(places + 1)
        try sets.dropLast().forEach { set in try ledger.attachSet(set, to: queue) }
        try ledger.attachSet(sets[0], to: queue)
        try ledger.attachSet(sets[places], to: queue)
        #expect(ledger.attached(among: sets, on: queue) == [0] + Array(2...places))
    }

    @Test func aQueueFullOfPinnedSetsRefusesAnother() throws {
        let queue = try GPU.current.queue
        let ledger = try ResidencyLedger(device: queue.device, queue: queue)
        let sets = try queue.device.residencySets(ledger.freePlaces + 1)
        try sets.dropLast().forEach { set in try ledger.attachSet(set, to: queue, evictable: false) }
        #expect(throws: RenderingError.unmet(.capacity(33, limit: 32))) { try ledger.attachSet(sets[sets.count - 1], to: queue) }
    }

    @Test func aSetLeavesTheQueueOnceItsOwnerIsGone() throws {
        let queue = try GPU.current.queue
        let ledger = try ResidencyLedger(device: queue.device, queue: queue)
        let sets = try queue.device.residencySets(3)
        let owner = NSObject()
        try ledger.attachSet(sets[0], to: queue, owner: owner, evictable: false)
        do {
            let closed = NSObject()
            try ledger.attachSet(sets[1], to: queue, owner: closed, evictable: false)
        }
        try ledger.attachSet(sets[2], to: queue)
        withExtendedLifetime(owner) { #expect(ledger.attached(among: sets, on: queue) == [0, 2]) }
    }

    @Test func aLayerTakesOnePlaceUntilItIsDetached() throws {
        let queue = try GPU.current.queue
        let ledger = try ResidencyLedger(device: queue.device, queue: queue)
        let layer = CAMetalLayer()
        layer.device = queue.device
        let places = ledger.freePlaces
        try ledger.attachLayer(layer, to: queue)
        try ledger.attachLayer(layer, to: queue)
        #expect(ledger.freePlaces == places - 1)
        ledger.detachLayer(layer, from: queue)
        #expect(ledger.freePlaces == places)
    }
}
