internal import Concurrency
internal import CustomDump
internal import Host
internal import Rendering
internal import TestSupport
internal import Testing

@testable internal import Imaging

// --- [FIXTURES] ------------------------------------------------------------------------

private struct HeldPicture: Sendable {
    let entered = Deferred<Void, Never>()
    let made = Deferred<Int, RenderingError>()

    func prepared() async throws(RenderingError) -> Int {
        entered.resolve()
        return try await made.wait().get()
    }
}

private func cache(_ limits: RasterCache<Int, Int>.Limits, clock: HeldClock = HeldClock()) -> RasterCache<Int, Int> { RasterCache(unobserved: limits, clock: clock) { raster in raster } }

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
        let (cache, picture) = (cache(.init()), HeldPicture())
        let first = Task.immediate { try await cache.prepare(1, picture.prepared) }
        _ = await picture.entered.wait()
        let second = Task.immediate { try await cache.prepare(1) { () async throws(RenderingError) in throw RenderingError.renderFailed(nil) } }
        cache.remove { key in key == 1 }
        let later = try await cache.prepare(1) { () async throws(RenderingError) in 20 }
        picture.made.resolve(10)
        let before = try await [first.value, second.value]
        expectNoDifference(before, [10, 10])
        expectNoDifference(later, 20)
        expectNoDifference(cache[1], 20)
    }

    @Test(arguments: [(nil, .pinned, 20), (10, .untilCritical, nil)] as [(Int?, RasterCache<Int, Int>.Keeping, Int?)]) func aRasterStoredMeanwhileOutlivesThePreparationItOvertook(
        bytes: Int?, keeping: RasterCache<Int, Int>.Keeping, kept: Int?
    ) async throws {
        let (cache, picture) = (cache(.init(bytes: bytes)), HeldPicture())
        let waiting = Task.immediate { try await cache.prepare(1, keeping: .pinned, picture.prepared) }
        _ = await picture.entered.wait()
        cache.store(20, for: 1, keeping: keeping)
        picture.made.resolve(10)
        let prepared = try await waiting.value
        expectNoDifference(prepared, 10)
        expectNoDifference(cache[1], kept)
    }

    @Test(
        arguments: [(.warning, .untilWarning, nil), (.warning, .untilCritical, 10), (.critical, .untilCritical, nil), (.critical, .pinned, 10)]
            as [(MemoryPressure, RasterCache<Int, Int>.Keeping, Int?)]) func pressureDuringPreparationDetachesOnlyTheRastersItWouldEvict(
            level: MemoryPressure, keeping: RasterCache<Int, Int>.Keeping, kept: Int?
        ) async throws
    {
        let (cache, picture) = (cache(.init()), HeldPicture())
        let waiting = Task.immediate { try await cache.prepare(1, keeping: keeping, picture.prepared) }
        _ = await picture.entered.wait()
        #expect(cache.applyMemoryPressure(level) == 0)
        picture.made.resolve(10)
        let made = try await waiting.value
        #expect(made == 10)
        #expect(cache[1] == kept)
    }

    @Test(arguments: [(.pinned, 0, 10), (.untilCritical, 1, 20)] as [(RasterCache<Int, Int>.Keeping, Int, Int)]) func aDelayedReaderSharesTheFirstAnswerEvenAfterEviction(
        keeping: RasterCache<Int, Int>.Keeping, evicted: Int, kept: Int
    ) async throws {
        let (cache, picture, executor) = (cache(.init()), HeldPicture(), ManualExecutor())
        defer { executor.release() }
        let first = Task.immediate { try await cache.prepare(1, keeping: .untilWarning, picture.prepared) }
        _ = await picture.entered.wait()
        let second = Task(executorPreference: executor) { try await cache.prepare(1, keeping: keeping) { () async throws(RenderingError) in throw .unmet(.requiredInput) } }
        executor.runUntilIdle()
        picture.made.resolve(10)
        let published = try await first.value
        #expect(published == 10)
        #expect(cache.applyMemoryPressure(.critical) == evicted)
        let replacement = try await cache.prepare(1) { () async throws(RenderingError) in 20 }
        #expect(replacement == kept)
        executor.release()
        let delayed = try await second.value
        #expect(delayed == 10)
        #expect(cache[1] == kept)
    }

    // --- [CANCELLATION]

    @Test func lettingGoOfAPreparationEndsItsWork() async {
        let cache = cache(.init())
        let (entered, ended) = (Deferred<Void, Never>(), Deferred<Bool, Never>())
        let waiting = Task.immediate {
            try await cache.prepare(1) { () async throws(RenderingError) in
                entered.resolve()
                _ = await Deferred<Void, Never>().outcome()
                ended.resolve(Task.isCancelled)
                return 10
            }
        }
        _ = await entered.wait()
        waiting.cancel()
        let wasCancelled = await ended.wait()
        #expect(wasCancelled == .success(true))
        await #expect(throws: RenderingError.cancelled) { try await waiting.value }
        expectNoDifference(cache.count, 0)
    }

    @Test func aReaderThatLeavesBeforeItHearsItsAnswerStoresNothing() async {
        let (cache, picture, executor) = (cache(.init()), HeldPicture(), ManualExecutor())
        let waiting = Task(executorPreference: executor) { try await cache.prepare(1, picture.prepared) }
        executor.runUntilIdle()
        _ = await picture.entered.wait()
        picture.made.resolve(10)
        waiting.cancel()
        executor.release()
        await #expect(throws: RenderingError.cancelled) { try await waiting.value }
        expectNoDifference(cache[1], nil)
    }

    @Test func aCancelledTaskStartsNoPreparation() async {
        let cache = cache(.init())
        let waiting = Task {
            Task.cancelCurrent()
            return try await cache.prepare(1) { () async throws(RenderingError) in
                Issue.record("A cancelled task prepared a raster")
                return 10
            }
        }
        await #expect(throws: RenderingError.cancelled) { try await waiting.value }
        expectNoDifference(cache.count, 0)
    }
}
