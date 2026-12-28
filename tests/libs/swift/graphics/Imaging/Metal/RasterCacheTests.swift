internal import CoreGraphics
internal import CoreImage
internal import CustomDump
internal import Fixtures
internal import Foundation
internal import Host
internal import Imaging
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

    @Test func pressureOfTheSystemReachesTheCache() async throws {
        let device = try GPU.current.device
        let cache = RasterCache()
        try cache.store(device.output(.rgba8, 8, 8, storage: .private), for: RasterCacheKey(tier: .viewportLayer, revision: revision(), on: device))
        let (levels, system) = AsyncStream<MemoryPressure>.makeStream()
        let observing = cache.observePressure(levels)
        system.yield(.warning)
        system.finish()
        await observing.value
        expectNoDifference(cache.count, 0)
    }

    // --- [PREPARATIONS]

    @Test func aPictureChangedWhileItIsPreparedReachesTheCallersBeforeTheChangeAlone() async throws {
        let device = try GPU.current.device
        let (old, new) = (try device.output(.rgba8, 8, 8, storage: .private), try device.output(.rgba8, 8, 8, storage: .private))
        let cache = RasterCache()
        let changed = try revision()
        let key = RasterCacheKey(tier: .viewportLayer, revision: changed, on: device)
        let (held, hold) = AsyncStream<Void>.makeStream()
        let first = Task.immediate {
            ObjectIdentifier(
                try await cache.prepare(key) { () async throws(RenderingError) in
                    _ = await held.first { _ in true }
                    return old
                })
        }
        let second = Task.immediate { ObjectIdentifier(try await cache.prepare(key) { () async throws(RenderingError) in throw RenderingError.renderFailed(nil) }) }
        cache.invalidate(changed)
        let later = ObjectIdentifier(try await cache.prepare(key) { () async throws(RenderingError) in new })
        hold.finish()
        let before = try await [first.value, second.value]
        #expect(before == [ObjectIdentifier(old), ObjectIdentifier(old)])
        #expect(later == ObjectIdentifier(new))
        #expect(cache.texture(for: key) === new)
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
        let reads = pictures.map { picture in picture.reads.load(ordering: .relaxed) }
        #expect(reads[0] > 0)
        expectNoDifference(reads[1], reads[0])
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
