internal import CoreGraphics
internal import CoreImage
internal import CustomDump
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import TestSupport
internal import Testing

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.metal4) struct RasterCacheTests {
    private let texture: any MTLTexture

    init() throws { texture = try MetalDevice.current.makeTexture(width: 8, height: 8, usage: .shaderRead, storageMode: .private) }

    private func revision() throws -> RasterRevision { try RasterRevision(CIImage(color: .clear).cropped(to: CGRect(x: 0, y: 0, width: 8, height: 8))) }

    private func key(_ tier: CacheTier, _ revision: RasterRevision) -> RasterCacheKey { RasterCacheKey(tier: tier, revision: revision, on: texture.device) }

    // --- [EVICTION]

    @Test func aFullTierDropsTheEntryReadLongestAgo() throws {
        let cache = RasterCache(configuration: .init(maxEntriesPerTier: 2))
        let keys = try (0..<3).map { _ in try key(.editBake, revision()) }
        try cache.store(texture, for: keys[0])
        try cache.store(texture, for: keys[1])
        #expect(cache.texture(for: keys[0]) != nil)
        try cache.store(texture, for: keys[2])
        expectNoDifference(keys.map { cache.texture(for: $0) != nil }, [true, false, true])
    }

    @Test func aReadKeepsAnEntryForItsFramesAndNoLonger() throws {
        let cache = RasterCache(configuration: .init(frameTTL: 3), clock: ScheduledClock())
        let layer = try key(.viewportLayer, revision())
        try cache.store(texture, for: layer)
        expectNoDifference([cache.advanceFrame(), cache.advanceFrame()], [0, 0])
        #expect(cache.texture(for: layer) != nil)
        expectNoDifference([cache.advanceFrame(), cache.advanceFrame(), cache.advanceFrame()], [0, 0, 1])
        expectNoDifference(cache.count, 0)
    }

    @Test func anIdleEntryLeavesAtItsLimit() throws {
        let clock = ScheduledClock()
        let cache = RasterCache(configuration: .init(idleDuration: .seconds(4)), clock: clock)
        try cache.store(texture, for: key(.postCrop, revision()))
        clock.advance(by: .seconds(4) - .nanoseconds(1))
        expectNoDifference(cache.sweepExpired(), 0)
        clock.advance(by: .nanoseconds(1))
        expectNoDifference(cache.sweepExpired(), 1)
    }

    @Test(arguments: [(MemoryPressure.warning, [CacheTier.editBake, .lanczosPyramid]), (.critical, [.editBake])]) func pressureSparesPinnedEntriesAndUnderAWarningWhatIsCostlyToBake(
        level: MemoryPressure, survivors: [CacheTier]
    ) async throws {
        let cache = RasterCache()
        let source = try revision()
        try cache.store(texture, for: key(.editBake, source), pinned: true)
        try [CacheTier.lanczosPyramid, .viewportLayer, .postCrop].forEach { try cache.store(texture, for: key($0, source)) }
        let (levels, feed) = AsyncStream<MemoryPressure>.makeStream()
        feed.yield(level)
        feed.finish()
        await cache.observePressure(levels).value
        expectNoDifference([CacheTier.editBake, .lanczosPyramid, .viewportLayer, .postCrop].filter { cache.count(in: $0) == 1 }, survivors)
    }

    // --- [INVALIDATION]

    @Test func invalidatingARevisionClearsItsTiersAlone() throws {
        let cache = RasterCache()
        let stale = try revision()
        let current = try key(.editBake, revision())
        try [key(.editBake, stale), key(.postCrop, stale), current].forEach { try cache.store(texture, for: $0, pinned: true) }
        cache.invalidate(stale)
        #expect(cache.texture(for: current) != nil)
        expectNoDifference(cache.count, 1)
    }

    @Test func invalidatedPreparationCompletesForBothWaitersWithoutPublishing() async throws {
        let cache = RasterCache()
        let raceRevision = try revision()
        let raceKey = key(.viewportLayer, raceRevision)
        let (releaseStream, releaseContinuation) = AsyncStream<Void>.makeStream()
        let prepareTask = Task.immediate { [texture] () async throws -> Int in
            let committed = try await cache.prepare(raceKey) { () async throws(RenderingError) in
                _ = await releaseStream.first { _ in true }
                return texture
            }
            return committed.width
        }
        let coalesced = Task.immediate { try await cache.prepare(raceKey) { () async throws(RenderingError) in throw RenderingError(.renderFailed(nil)) }.width }
        cache.invalidate(raceRevision)
        releaseContinuation.yield()
        releaseContinuation.finish()
        let preparedWidth = try await prepareTask.value
        let coalescedWidth = try await coalesced.value
        expectNoDifference(preparedWidth, texture.width)
        expectNoDifference(coalescedWidth, texture.width)
        expectNoDifference(cache.count, 0)
    }
}
