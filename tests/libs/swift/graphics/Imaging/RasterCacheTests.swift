internal import CustomDump
internal import Foundation
internal import Host
internal import Imaging
internal import Rendering
internal import TestSupport
internal import Testing

// --- [FIXTURES] ------------------------------------------------------------------------

private func cache(_ limits: RasterCache<Int, Int>.Limits, clock: HeldClock = HeldClock()) -> RasterCache<Int, Int> { RasterCache(limits, clock: clock) { raster in raster } }

// --- [TESTS] ---------------------------------------------------------------------------

struct RasterCacheTests {

    // --- [EVICTION]

    @Test(arguments: [.init(count: 2), .init(bytes: 4)] as [RasterCache<Int, Int>.Limits]) func aFullCacheDropsWhatNobodyReadForLongest(limits: RasterCache<Int, Int>.Limits) {
        let cache = cache(limits)
        [1, 2].forEach { key in cache.store(2, for: key) }
        _ = cache[1]
        cache.store(2, for: 3)
        expectNoDifference([1, 2, 3].map { key in cache[key] }, [2, nil, 2])
    }

    @Test func aRasterLeavesOnceNoFrameReadIt() {
        let cache = cache(.init(unreadFrames: 3, idle: nil))
        cache.store(1, for: 1)
        cache.store(1, for: 2, keeping: .pinned)
        expectNoDifference((0..<2).map { _ in cache.advanceFrame() }, [0, 0])
        _ = cache[1]
        expectNoDifference((0..<3).map { _ in cache.advanceFrame() }, [0, 0, 1])
        expectNoDifference(cache[2], 1)
    }

    @Test func aRasterLeavesOnceItIsIdleForItsLimit() {
        let clock = HeldClock()
        let cache = cache(.init(unreadFrames: nil, idle: .seconds(4)), clock: clock)
        cache.store(1, for: 1)
        cache.store(1, for: 2, keeping: .pinned)
        clock.advance(by: .seconds(1))
        _ = cache[1]
        let left = [Duration.seconds(4) - .nanoseconds(1), .nanoseconds(1)].map { step in
            clock.advance(by: step)
            return cache.removeExpired()
        }
        expectNoDifference(left, [0, 1])
    }

    @Test(arguments: [(.normal, [1, 1, 1]), (.warning, [nil, 1, 1]), (.critical, [nil, nil, 1])] as [(MemoryPressure, [Int?])]) func pressureTakesWhatIsKeptLeastFirstAndPinnedRastersNever(
        level: MemoryPressure, kept: [Int?]
    ) {
        let cache = cache(.init())
        zip([1, 2, 3], [.untilWarning, .untilCritical, .pinned] as [RasterCache<Int, Int>.Keeping]).forEach { key, keeping in cache.store(1, for: key, keeping: keeping) }
        expectNoDifference(cache.applyMemoryPressure(level), 3 - kept.compactMap(\.self).count)
        expectNoDifference([1, 2, 3].map { key in cache[key] }, kept)
    }

    @Test func pressureOfTheSystemReachesTheCache() async {
        let cache = cache(.init())
        cache.store(1, for: 1, keeping: .untilWarning)
        let (levels, system) = AsyncStream<MemoryPressure>.makeStream()
        let observing = cache.observePressure(levels)
        system.yield(.warning)
        system.finish()
        await observing.value
        expectNoDifference(cache.count, 0)
    }

    // --- [PREPARATIONS]

    @Test func aRasterChangedWhileItIsPreparedReachesTheCallersBeforeTheChangeAlone() async throws {
        let cache = cache(.init())
        let (held, hold) = AsyncStream<Void>.makeStream()
        let first = Task.immediate {
            try await cache.prepare(1) { () async throws(RenderingError) in
                _ = await held.first { _ in true }
                return 10
            }
        }
        let second = Task.immediate { try await cache.prepare(1) { () async throws(RenderingError) in throw RenderingError.renderFailed(nil) } }
        cache.remove { key in key == 1 }
        let later = try await cache.prepare(1) { () async throws(RenderingError) in 20 }
        hold.finish()
        let before = try await [first.value, second.value]
        expectNoDifference(before, [10, 10])
        expectNoDifference(later, 20)
        expectNoDifference(cache[1], 20)
    }

    @Test func lettingGoOfAPreparationEndsItsWork() async {
        let cache = cache(.init())
        let (held, hold) = AsyncStream<Void>.makeStream()
        let (endings, ended) = AsyncStream<Bool>.makeStream()
        let waiting = Task.immediate {
            try await cache.prepare(1) { () async throws(RenderingError) in
                _ = await held.first { _ in true }
                ended.yield(Task.isCancelled)
                return 10
            }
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
