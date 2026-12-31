internal import Fixtures
internal import Foundation
@unsafe @preconcurrency internal import Metal
internal import QuartzCore
internal import SchedulingLayout
internal import TestSupport
internal import Testing

@testable internal import Rendering

// --- [FIXTURES] ------------------------------------------------------------------------

extension MTLDevice { fileprivate func residencySets(_ count: Int) throws -> [any MTLResidencySet] { try (0..<count).map { _ in try makeResidencySet(descriptor: MTLResidencySetDescriptor()) } } }

extension QueueResidency {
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

@Suite(.gpu) struct QueueResidencyTests {

    // --- [ROOTS]

    @Test func aFrameHoldsATextureAndItsViewsOnceAndTileMemoryNever() throws {
        let device = try GPU.current.device
        let texture = try device.output(.rgba8, 16, 16)
        let view = try #require(texture.makeTextureView(pixelFormat: .rgba8Unorm_srgb))
        let nested = try #require(view.makeTextureView(pixelFormat: .rgba8Unorm))
        let tile = try device.texture(texture.pixelFormat, texture.width, texture.height, usage: .renderTarget, storage: .memoryless)
        var recording = RecordingResidency()
        recording.retain([nested, view, texture, texture, tile])
        let retentions = recording.retentions
        #expect(retentions.allocations.map(ObjectIdentifier.init) == [ObjectIdentifier(texture)])
        #expect(retentions.resources.count == 4)
        #expect(Set(retentions.resources.map(ObjectIdentifier.init)) == Set([nested, view, texture, tile].map(ObjectIdentifier.init)))
    }

    @Test func aViewOfASparseVolumeHoldsItsRootAndTheHeapOfItsPages() async throws {
        let descriptor = MTLTextureDescriptor()
        (descriptor.textureType, descriptor.pixelFormat, descriptor.storageMode, descriptor.usage) = (.type3D, .r32Float, .private, [.shaderRead, .pixelFormatView])
        (descriptor.width, descriptor.height, descriptor.depth, descriptor.placementSparsePageSize) = (64, 64, 64, .size16)
        let ring = try FrameRing.alone(on: GPU.current.device)
        weak var root: (any MTLTexture)?
        weak var pages: (any MTLHeap)?
        func submitted() async throws -> GPUSubmission {
            let volume = try ring.device.texture(descriptor)
            try VolumePages.back(volume, over: [scheduling_region(origin: (0, 0, 0), extent: (1, 1, 1))], pageSize: .size16)
            let nested = try #require(volume.makeTextureView(pixelFormat: .r32Uint)?.makeTextureView(pixelFormat: .r32Float))
            let heap = try #require(VolumePages.of(volume)?.heap)
            #expect(QueueResidency.roots(of: [nested, volume]).map(ObjectIdentifier.init) == [ObjectIdentifier(volume), ObjectIdentifier(heap)])
            (root, pages) = (volume, heap)
            return try await ring.submit { graph in graph.retain(nested) }
        }
        let ticket = try await ring.commandQueue.held(by: #require(ring.device.makeSharedEvent())) {
            let ticket = try await submitted()
            let executor = ManualExecutor()
            let reader = Task(executorPreference: executor) { try await ticket.completion() }
            executor.runUntilIdle()
            reader.cancel()
            executor.release()
            await #expect(throws: RenderingError.cancelled) { try await reader.value }
            #expect(root != nil)
            #expect(pages != nil)
            #expect(ring.inFlightCount == 1)
            return ticket
        }
        _ = try await ticket.completion()
        try await ring.waitForRetirement()
    }

    // --- [OWNERS]

    @Test func memoryTwoOwnersRegisteredLeavesWithTheLastOfThem() throws {
        let queue = try GPU.current.queue
        let residency = try QueueResidency(device: queue.device, queue: queue)
        let shared = try queue.device.buffer(of: UInt8.self, count: 1)
        let owners = [NSObject(), NSObject()]
        owners.forEach { owner in residency.updatePersistent(adding: [shared], owner: ObjectIdentifier(owner)) }
        let left = owners.map { owner in
            residency.updatePersistent(removing: [shared], owner: ObjectIdentifier(owner))
            return residency.persistentUsage.allocations
        }
        #expect(left == [1, 0])
    }

    // --- [SUBMISSIONS]

    @Test func workPastTheMemoryLimitIsRefusedAndLeavesNothingBehind() throws {
        let queue = try GPU.current.queue
        let device = queue.device
        func memory(_ mebibytes: Int) throws -> any MTLBuffer { try device.buffer(of: UInt8.self, count: mebibytes << 20) }
        let (owned, sent, next, unheld) = (try memory(1), try memory(2), try memory(3), try memory(16))
        let bytes = { (buffers: [any MTLBuffer]) in buffers.reduce(0) { total, buffer in total + buffer.allocatedSize } }
        let limit = bytes([owned, sent, next]) - 1
        let residency = try QueueResidency(device: device, queue: queue, configuration: .init(memoryLimit: limit))
        try residency.registerPersistent([owned])
        let first = try residency.hold(SubmissionRetentions(allocations: [sent]))
        #expect(throws: RenderingError.unmet(.workingSet(bytes: limit + 1, limit: limit))) { try residency.hold(SubmissionRetentions(allocations: [next])) }
        let again = try residency.hold(SubmissionRetentions(allocations: [owned, sent]))
        (0..<2).forEach { _ in residency.release(first) }
        #expect(throws: RenderingError.unmet(.workingSet(bytes: limit + 1, limit: limit)), "Memory a later submission reads was given up") {
            try residency.hold(SubmissionRetentions(allocations: [next]))
        }
        residency.release(again)
        let last = try residency.hold(SubmissionRetentions(allocations: [next]))
        #expect(last.allAllocations.map(ObjectIdentifier.init) == [ObjectIdentifier(next)])
        let alone = [owned, sent, next, unheld]
        #expect(throws: RenderingError.unmet(.capacity(bytes(alone), limit: limit)), "Memory no submission can free was waited for") { try residency.hold(SubmissionRetentions(allocations: alone)) }
        withExtendedLifetime(unheld) { #expect(device.currentAllocatedSize > limit, "The device allocated too little for the limit to be read") }
    }

    // --- [ATTACHED_SETS]

    @Test func aFullQueueGivesUpTheSetUsedLongestAgo() throws {
        let queue = try GPU.current.queue
        let residency = try QueueResidency(device: queue.device, queue: queue)
        let places = residency.freePlaces
        let sets = try queue.device.residencySets(places + 1)
        try sets.dropLast().forEach { set in try residency.attachSet(set) }
        try residency.attachSet(sets[0])
        try residency.attachSet(sets[places])
        #expect(residency.attached(among: sets) == [0] + Array(2...places))
    }

    @Test func aQueueFullOfPinnedSetsRefusesAnother() throws {
        let queue = try GPU.current.queue
        let residency = try QueueResidency(device: queue.device, queue: queue)
        let sets = try queue.device.residencySets(residency.freePlaces + 1)
        try sets.dropLast().forEach { set in try residency.attachSet(set, evictable: false) }
        #expect(throws: RenderingError.unmet(.capacity(33, limit: 32))) { try residency.attachSet(sets[sets.count - 1]) }
    }

    @Test func aSetLeavesTheQueueOnceItsOwnerIsGone() throws {
        let queue = try GPU.current.queue
        let residency = try QueueResidency(device: queue.device, queue: queue)
        let sets = try queue.device.residencySets(3)
        let owner = NSObject()
        try residency.attachSet(sets[0], owner: owner, evictable: false)
        do {
            let closed = NSObject()
            try residency.attachSet(sets[1], owner: closed, evictable: false)
        }
        try residency.attachSet(sets[2])
        withExtendedLifetime(owner) { #expect(residency.attached(among: sets) == [0, 2]) }
    }

    @MainActor @Test func aLayerTakesOnePlaceUntilItIsDetached() throws {
        let queue = try GPU.current.queue
        let residency = try QueueResidency(device: queue.device, queue: queue)
        CATransaction.begin()
        defer { CATransaction.commit() }
        let layer = CAMetalLayer()
        layer.device = queue.device
        let places = residency.freePlaces
        try residency.attachLayer(layer)
        try residency.attachLayer(layer)
        #expect(residency.freePlaces == places - 1)
        residency.detachLayer(layer)
        #expect(residency.freePlaces == places)
    }
}
