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

    fileprivate func attached(among sets: [any MTLResidencySet]) -> [Int] {
        sets.indices.filter { index in
            let count = activeQueueSetCount
            detachSet(sets[index])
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
        let retentions = recording.retentions
        #expect(retentions.allocations.map(ObjectIdentifier.init) == [ObjectIdentifier(texture)])
        #expect(retentions.resources.count == 3)
        #expect(Set(retentions.resources.map(ObjectIdentifier.init)) == [ObjectIdentifier(view), ObjectIdentifier(texture), ObjectIdentifier(tile)])
    }

    // --- [SUBMISSIONS]

    @Test func workPastTheMemoryLimitIsRefusedAndLeavesNothingBehind() throws {
        let queue = try GPU.current.queue
        let device = queue.device
        func memory(_ mebibytes: Int) throws -> any MTLBuffer { try device.buffer(of: UInt8.self, count: mebibytes << 20) }
        let (owned, sent, next, unheld) = (try memory(1), try memory(2), try memory(3), try memory(16))
        let bytes = { (buffers: [any MTLBuffer]) in buffers.reduce(0) { total, buffer in total + buffer.allocatedSize } }
        let limit = bytes([owned, sent, next]) - 1
        let ledger = try ResidencyLedger(device: device, queue: queue, configuration: .init(memoryLimit: limit))
        ledger.registerPersistent([owned])
        let first = try ledger.hold(SubmissionRetentions(allocations: [sent]))
        #expect(throws: RenderingError.unmet(.workingSet(bytes: limit + 1, limit: limit))) { try ledger.hold(SubmissionRetentions(allocations: [next])) }
        let again = try ledger.hold(SubmissionRetentions(allocations: [owned, sent]))
        ledger.release(first)
        #expect(throws: RenderingError.unmet(.workingSet(bytes: limit + 1, limit: limit)), "Memory a later submission reads was given up") {
            try ledger.hold(SubmissionRetentions(allocations: [next]))
        }
        ledger.release(again)
        let last = try ledger.hold(SubmissionRetentions(allocations: [next]))
        #expect(last.allAllocations.map(ObjectIdentifier.init) == [ObjectIdentifier(next)])
        withExtendedLifetime(unheld) { #expect(device.currentAllocatedSize > limit, "The device allocated too little for the limit to be read") }
    }

    // --- [ATTACHED_SETS]

    @Test func aFullQueueGivesUpTheSetUsedLongestAgo() throws {
        let queue = try GPU.current.queue
        let ledger = try ResidencyLedger(device: queue.device, queue: queue)
        let places = ledger.freePlaces
        let sets = try queue.device.residencySets(places + 1)
        try sets.dropLast().forEach { set in try ledger.attachSet(set) }
        try ledger.attachSet(sets[0])
        try ledger.attachSet(sets[places])
        #expect(ledger.attached(among: sets) == [0] + Array(2...places))
    }

    @Test func aQueueFullOfPinnedSetsRefusesAnother() throws {
        let queue = try GPU.current.queue
        let ledger = try ResidencyLedger(device: queue.device, queue: queue)
        let sets = try queue.device.residencySets(ledger.freePlaces + 1)
        try sets.dropLast().forEach { set in try ledger.attachSet(set, evictable: false) }
        #expect(throws: RenderingError.unmet(.capacity(33, limit: 32))) { try ledger.attachSet(sets[sets.count - 1]) }
    }

    @Test func aSetLeavesTheQueueOnceItsOwnerIsGone() throws {
        let queue = try GPU.current.queue
        let ledger = try ResidencyLedger(device: queue.device, queue: queue)
        let sets = try queue.device.residencySets(3)
        let owner = NSObject()
        try ledger.attachSet(sets[0], owner: owner, evictable: false)
        do {
            let closed = NSObject()
            try ledger.attachSet(sets[1], owner: closed, evictable: false)
        }
        try ledger.attachSet(sets[2])
        withExtendedLifetime(owner) { #expect(ledger.attached(among: sets) == [0, 2]) }
    }

    @Test func aLayerTakesOnePlaceUntilItIsDetached() throws {
        let queue = try GPU.current.queue
        let ledger = try ResidencyLedger(device: queue.device, queue: queue)
        let layer = CAMetalLayer()
        layer.device = queue.device
        let places = ledger.freePlaces
        try ledger.attachLayer(layer)
        try ledger.attachLayer(layer)
        #expect(ledger.freePlaces == places - 1)
        ledger.detachLayer(layer)
        #expect(ledger.freePlaces == places)
    }
}
