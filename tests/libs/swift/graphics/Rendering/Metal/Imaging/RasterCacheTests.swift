internal import CoreGraphics
internal import CoreImage
internal import CustomDump
internal import Fixtures
internal import Foundation
internal import Host
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import Synchronization
internal import TestSupport
internal import Testing

// --- [FIXTURES] ------------------------------------------------------------------------

private final class CountedPicture: NSObject, Sendable {
    let reads = Atomic(0)

    override func provideImageData(_ data: UnsafeMutableRawPointer, bytesPerRow: Int, origin _: Int, _: Int, size _: Int, _ height: Int, userInfo _: Any?) {
        reads.add(1, ordering: .relaxed)
        unsafe data.initializeMemory(as: UInt8.self, repeating: .max, count: bytesPerRow * height)
    }
}

private func revision() throws -> RasterRevision { try RasterRevision(CIImage(color: .clear).cropped(to: CGRect(x: 0, y: 0, width: 8, height: 8))) }

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.gpu, .timeLimit(.minutes(1))) struct RasterCacheTests {

    // --- [EVICTION]

    @Test func aFullTierDropsWhatNobodyReadForLongest() throws {
        let device = try GPU.current.device
        let texture = try device.output(.rgba8, 8, 8, storage: .private)
        let cache = RasterCache(configuration: .init(maxEntriesPerTier: 2))
        let keys = try (0..<3).map { _ in try RasterCacheKey(tier: .editBake, revision: revision(), on: device) }
        try cache.store(texture, for: keys[0])
        try cache.store(texture, for: keys[1])
        #expect(cache.texture(for: keys[0]) != nil)
        try cache.store(texture, for: keys[2])
        expectNoDifference(keys.map { key in cache.texture(for: key) != nil }, [true, false, true])
    }

    @Test func aTextureLeavesOnceNoFrameReadItForItsLifetime() throws {
        let device = try GPU.current.device
        let texture = try device.output(.rgba8, 8, 8, storage: .private)
        let cache = RasterCache(configuration: .init(frameTTL: 3), clock: HeldClock())
        let (read, pinned) = try (RasterCacheKey(tier: .viewportLayer, revision: revision(), on: device), RasterCacheKey(tier: .viewportLayer, revision: revision(), on: device))
        try cache.store(texture, for: read)
        try cache.store(texture, for: pinned, pinned: true)
        expectNoDifference((0..<2).map { _ in cache.advanceFrame() }, [0, 0])
        #expect(cache.texture(for: read) != nil)
        expectNoDifference((0..<3).map { _ in cache.advanceFrame() }, [0, 0, 1])
        #expect(cache.texture(for: pinned) != nil)
    }

    @Test func aTextureLeavesOnceItIsIdleForItsLimit() throws {
        let device = try GPU.current.device
        let clock = HeldClock()
        let cache = RasterCache(configuration: .init(idleDuration: .seconds(4)), clock: clock)
        try cache.store(device.output(.rgba8, 8, 8, storage: .private), for: RasterCacheKey(tier: .postCrop, revision: revision(), on: device))
        clock.advance(by: .seconds(4) - .nanoseconds(1))
        expectNoDifference(cache.sweepExpired(), 0)
        clock.advance(by: .nanoseconds(1))
        expectNoDifference(cache.sweepExpired(), 1)
    }

    @Test(arguments: [(.normal, [1, 1, 1, 2]), (.warning, [1, 1, 0, 1]), (.critical, [0, 0, 0, 1])] as [(MemoryPressure, [Int])]) func pressureTakesTheLayersOfAViewFirstAndPinnedTexturesNever(
        level: MemoryPressure, kept: [Int]
    ) async throws {
        let device = try GPU.current.device
        let texture = try device.output(.rgba8, 8, 8, storage: .private)
        let cache = RasterCache()
        let tiers: [CacheTier] = [.lanczosPyramid, .editBake, .viewportLayer, .postCrop]
        try tiers.forEach { tier in try cache.store(texture, for: RasterCacheKey(tier: tier, revision: revision(), on: device)) }
        try cache.store(texture, for: RasterCacheKey(tier: .postCrop, revision: revision(), on: device), pinned: true)
        let (levels, system) = AsyncStream<MemoryPressure>.makeStream()
        let observing = cache.observePressure(levels)
        system.yield(level)
        system.finish()
        await observing.value
        expectNoDifference(tiers.map { tier in cache.count(in: tier) }, kept)
    }

    // --- [PREPARATIONS]

    @Test func aPictureChangedWhileItIsPreparedReachesItsWaitersAndNotTheCache() async throws {
        let device = try GPU.current.device
        let texture = try device.output(.rgba8, 8, 8, storage: .private)
        let cache = RasterCache()
        let changed = try revision()
        let key = RasterCacheKey(tier: .viewportLayer, revision: changed, on: device)
        let (held, hold) = AsyncStream<Void>.makeStream()
        let first = Task.immediate {
            try await cache.prepare(key) { () async throws(RenderingError) in
                _ = await held.first { _ in true }
                return texture
            }.width
        }
        let second = Task.immediate { try await cache.prepare(key) { () async throws(RenderingError) in throw RenderingError.renderFailed(nil) }.width }
        cache.invalidate(changed)
        hold.finish()
        let widths = try await [first.value, second.value]
        expectNoDifference(widths, [8, 8])
        expectNoDifference(cache.count, 0)
    }

    @Test func lettingGoOfAPreparationEndsItsRender() async throws {
        let device = try GPU.current.device
        let texture = try device.output(.rgba8, 8, 8, storage: .private)
        let key = try RasterCacheKey(tier: .viewportLayer, revision: revision(), on: device)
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

    // --- [PYRAMIDS]

    @Test func readsAPictureOnceForAllLevelsOfItsPyramid() async throws {
        let queue = try ImagingQueue(device: GPU.current.device, depth: .double)
        let pictures = (0..<2).map { _ in CountedPicture() }
        let revisions = try pictures.map { picture in
            try RasterRevision(CIImage(imageProvider: picture, size: 8, 8, format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.displayP3), options: nil))
        }
        _ = try await RasterCache().buildLanczosPyramid(from: revisions[0], levels: 1, using: queue)
        _ = try await RasterCache().buildLanczosPyramid(from: revisions[1], levels: 3, using: queue)
        expectNoDifference(pictures[1].reads.load(ordering: .relaxed), pictures[0].reads.load(ordering: .relaxed))
    }

    @Test func aPyramidKeepsItsTopAtTheTop() async throws {
        let queue = try ImagingQueue(device: GPU.current.device, depth: .double)
        let bottom = CIImage(color: .white).cropped(to: CGRect(x: 0, y: 0, width: 8, height: 4))
        let picture = CIImage(color: .black).cropped(to: CGRect(x: 0, y: 4, width: 8, height: 4)).composited(over: bottom)
        let pyramid = try await RasterCache().buildLanczosPyramid(from: RasterRevision(picture), levels: 3, using: queue)
        let smallest = try #require(pyramid.last)
        let pixels = try await self.pixels(of: smallest, using: queue)
        #expect(pixels[0, 0].x < 0.3)
        #expect(pixels[0, 1].x > 0.7)
    }

    @Test func aPyramidEndsAtOnePixelAndFadesNoEdge() async throws {
        let queue = try ImagingQueue(device: GPU.current.device, depth: .double)
        let picture = CIImage(color: .white).cropped(to: CGRect(x: 3, y: 5, width: 11, height: 5))
        let pyramid = try await RasterCache().buildLanczosPyramid(from: RasterRevision(picture), levels: .max, using: queue)
        expectNoDifference(pyramid.map { level in SIMD2(level.width, level.height) }, [SIMD2(11, 5), SIMD2(5, 2), SIMD2(2, 1), SIMD2(1, 1)])
        let white = SIMD4<Float16>(repeating: 1)
        let smallest = try #require(pyramid.last)
        let pixels = try await self.pixels(of: smallest, using: queue)
        expectNoDifference(pixels[0, 0].snapped(to: white, within: 0.002), white)
    }

    private func pixels(of level: any MTLTexture, using queue: ImagingQueue) async throws -> Raster<SIMD4<Float16>> {
        let copied = try queue.makeTexture(width: level.width, height: level.height, storageMode: .shared)
        _ = try await queue.ring.submit { graph throws(RenderingError) in try graph.encode(.copy(from: level, to: copied)) }.completion()
        return try copied.raster(.rgba16)
    }

    // --- [EDITS]

    @Test func anEditIsBakedNoLargerThanItsLimit() async throws {
        let queue = try ImagingQueue(device: GPU.current.device, depth: .double)
        let picture = CIImage(color: .white).cropped(to: CGRect(x: 3, y: 5, width: 11, height: 5))
        let baked = try await RasterCache(configuration: .init(maxEditBakeDimension: 8)).bakeEdit(RasterRevision(picture), using: queue)
        expectNoDifference([baked.width, baked.height], [8, 4])
    }
}
