internal import CoreGraphics
internal import CoreImage
internal import CustomDump
internal import Fixtures
internal import Host
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import TestSupport
internal import Testing

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.timeLimit(.minutes(1))) struct RasterCacheTests {
    @Test(.gpu) func evictsStaleTexturesAndRetainsPinnedEdits() throws {
        let device = try GPU.current.device
        let texture = try device.output(.rgba8, 8, 8, storage: .private)
        let clock = HeldClock()
        let policy = RasterCache.Configuration(frameTTL: 3, idleDuration: .seconds(4), maxEntriesPerTier: 2)
        let cache = RasterCache(configuration: policy, clock: clock)
        let pixels = CIImage(color: .clear).cropped(to: CGRect(x: 0, y: 0, width: texture.width, height: texture.height))
        let revisionA = try RasterRevision(pixels)
        let revisionD = try RasterRevision(pixels)
        let keyA = RasterCacheKey(tier: .editBake, revision: revisionA, on: device)
        let keyB = RasterCacheKey(tier: .editBake, revision: try RasterRevision(pixels), on: device)
        let keyC = RasterCacheKey(tier: .editBake, revision: try RasterRevision(pixels), on: device)
        let keyD = RasterCacheKey(tier: .editBake, revision: revisionD, on: device)
        try cache.store(texture, for: keyA)
        try cache.store(texture, for: keyB)
        #expect(cache.texture(for: keyA) != nil)
        try cache.store(texture, for: keyC)
        let evictedB = cache.texture(for: keyB) == nil
        #expect(evictedB)
        #expect(cache.texture(for: keyA) != nil)
        try cache.store(texture, for: keyA)
        try cache.store(texture, for: keyD)
        let evictedC = cache.texture(for: keyC) == nil
        #expect(evictedC)
        #expect(cache.texture(for: keyA) != nil)
        cache.invalidate(revisionA)
        cache.invalidate(revisionD)
        expectNoDifference(cache.count, 0)

        let viewportKey = RasterCacheKey(tier: .viewportLayer, revision: revisionA, on: device)
        let cropKey = RasterCacheKey(tier: .postCrop, revision: revisionA, on: device)
        try cache.store(texture, for: keyA, pinned: true)
        try cache.store(texture, for: viewportKey)
        try cache.store(texture, for: cropKey)
        expectNoDifference(cache.count, 3)
        expectNoDifference(cache.applyMemoryPressure(.warning), 2)
        expectNoDifference(cache.count, 1)

        try cache.store(texture, for: viewportKey)
        (1..<policy.frameTTL).forEach { _ in cache.advanceFrame() }
        #expect(cache.texture(for: viewportKey) != nil)
        (1..<policy.frameTTL).forEach { _ in cache.advanceFrame() }
        expectNoDifference(cache.count(in: .viewportLayer), 1)
        expectNoDifference(cache.advanceFrame(), 1)
        expectNoDifference(cache.count(in: .viewportLayer), 0)

        try cache.store(texture, for: cropKey)
        clock.advance(by: policy.idleDuration - .nanoseconds(1))
        expectNoDifference(cache.sweepExpired(), 0)
        clock.advance(by: .nanoseconds(1))
        expectNoDifference(cache.sweepExpired(), 1)

        try cache.store(texture, for: viewportKey)
        expectNoDifference(cache.applyMemoryPressure(.critical), 1)
        #expect(cache.texture(for: keyA) != nil)

        let maxTTLCache = RasterCache(configuration: .init(frameTTL: .max), clock: clock)
        try maxTTLCache.store(texture, for: viewportKey)
        expectNoDifference(maxTTLCache.advanceFrame(), 0)
    }

    @Test(.gpu) func invalidatedPreparationCompletesForBothWaitersWithoutPublishing() async throws {
        let device = try GPU.current.device
        let texture = try device.output(.rgba8, 8, 8, storage: .private)
        let cache = RasterCache()
        let raceRevision = try RasterRevision(CIImage(color: .clear).cropped(to: CGRect(x: 0, y: 0, width: texture.width, height: texture.height)))
        let raceKey = RasterCacheKey(tier: .viewportLayer, revision: raceRevision, on: device)
        let (releaseStream, releaseContinuation) = AsyncStream<Void>.makeStream()
        let prepareTask = Task.immediate { () async throws -> Int in
            let committed = try await cache.prepare(raceKey) { () async throws(RenderingError) in
                _ = await releaseStream.first { _ in true }
                return texture
            }
            return committed.width
        }
        let coalesced = Task.immediate { try await cache.prepare(raceKey) { () async throws(RenderingError) in throw RenderingError.renderFailed(nil) }.width }
        cache.invalidate(raceRevision)
        releaseContinuation.yield()
        releaseContinuation.finish()
        let preparedWidth = try await prepareTask.value
        let coalescedWidth = try await coalesced.value
        expectNoDifference(preparedWidth, texture.width)
        expectNoDifference(coalescedWidth, texture.width)
        let cleared = cache.texture(for: raceKey) == nil
        #expect(cleared)

        let (stream, continuation) = AsyncStream<MemoryPressure>.makeStream()
        try cache.store(texture, for: raceKey)
        let pressureTask = cache.observePressure(stream)
        continuation.yield(.warning)
        continuation.finish()
        await pressureTask.value
        expectNoDifference(cache.count(in: .viewportLayer), 0)
        cache.stopObservingPressure()
    }

    @Test(.gpu) func lettingGoOfAPreparationEndsItsRender() async throws {
        let device = try GPU.current.device
        let texture = try device.output(.rgba8, 8, 8, storage: .private)
        let revision = try RasterRevision(CIImage(color: .clear).cropped(to: CGRect(x: 0, y: 0, width: texture.width, height: texture.height)))
        let key = RasterCacheKey(tier: .viewportLayer, revision: revision, on: device)
        let cache = RasterCache()
        let (held, hold) = AsyncStream<Void>.makeStream()
        let (endings, ended) = AsyncStream<Bool>.makeStream()
        let waiting = Task.immediate {
            try await cache.prepare(key) { () async throws(RenderingError) in
                _ = await held.first { _ in true }
                ended.yield(Task.isCancelled)
                return texture
            }.width
        }
        waiting.cancel()
        let wasEnded = await endings.first { _ in true }
        hold.finish()
        let outcome = await waiting.result
        expectNoDifference(wasEnded, true)
        #expect(throws: RenderingError.cancelled) { try outcome.get() }
        expectNoDifference(cache.count, 0)
    }
}
