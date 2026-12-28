internal import CustomDump
internal import Host
internal import Testing

@testable internal import Imaging

// --- [FIXTURES] ------------------------------------------------------------------------

extension TieredCache<Int, Int> {
    fileprivate mutating func hold(_ key: Int, in tier: CacheTier = .editBake, isPinned: Bool = false) { insert(key, for: key, in: tier, cost: 1, isPinned: isPinned, at: .zero) }
}

// --- [TESTS] ---------------------------------------------------------------------------

struct TieredCacheTests {
    @Test func aFullTierDropsWhatNobodyReadForLongest() {
        var cache = TieredCache<Int, Int>(.init(maxEntriesPerTier: 2))
        cache.hold(1)
        cache.hold(2)
        _ = cache.read(1, in: .editBake, at: .zero)
        cache.hold(3)
        expectNoDifference([1, 2, 3].map { key in cache.read(key, in: .editBake, at: .zero) }, [1, nil, 3])
    }

    @Test func anEntryLeavesOnceNoFrameReadItForItsLifetime() {
        var cache = TieredCache<Int, Int>(.init(unreadFrames: 3))
        cache.hold(1)
        cache.hold(2, isPinned: true)
        expectNoDifference((0..<2).map { _ in cache.advanceFrame(at: .zero) }, [0, 0])
        _ = cache.read(1, in: .editBake, at: .zero)
        expectNoDifference((0..<3).map { _ in cache.advanceFrame(at: .zero) }, [0, 0, 1])
        expectNoDifference(cache.read(2, in: .editBake, at: .zero), 2)
    }

    @Test func anEntryLeavesOnceItIsIdleForItsLimit() {
        var cache = TieredCache<Int, Int>(.init(idleDuration: .seconds(4)))
        cache.hold(1)
        cache.hold(2, isPinned: true)
        _ = cache.read(1, in: .editBake, at: .seconds(1))
        expectNoDifference([Duration.seconds(5) - .nanoseconds(1), .seconds(5)].map { now in cache.removeExpired(at: now) }, [0, 1])
    }

    @Test(arguments: [(.normal, [1, 1, 1, 2]), (.warning, [1, 1, 0, 1]), (.critical, [0, 0, 0, 1])] as [(MemoryPressure, [Int])]) func pressureTakesTheLayersOfAViewFirstAndPinnedEntriesNever(
        level: MemoryPressure, kept: [Int]
    ) {
        var cache = TieredCache<Int, Int>(.standard)
        let tiers: [CacheTier] = [.lanczosPyramid, .editBake, .viewportLayer, .postCrop]
        tiers.forEach { tier in cache.hold(1, in: tier) }
        cache.hold(2, in: .postCrop, isPinned: true)
        expectNoDifference(cache.release(under: level), 5 - kept.reduce(0, +))
        expectNoDifference(tiers.map { tier in cache.count(in: tier) }, kept)
    }
}
