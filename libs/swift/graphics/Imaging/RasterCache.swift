public import CoreGraphics
@unsafe @preconcurrency public import CoreImage
internal import CoreImage.CIFilterBuiltins
public import Foundation
package import Host
@unsafe @preconcurrency public import Metal
internal import OrderedCollections
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

public enum CacheTier: CaseIterable, Hashable, Sendable {
    case lanczosPyramid
    case editBake
    case viewportLayer
    case postCrop
}

// --- [MODELS] --------------------------------------------------------------------------

public struct RasterCacheKey: Hashable, Sendable {
    public let tier: CacheTier
    public let identifier: String
    public let generation: UInt64
    public let level: Int

    public init(tier: CacheTier, identifier: String, generation: UInt64 = 0, level: Int = 0) {
        self.tier = tier
        self.identifier = identifier
        self.generation = generation
        self.level = level
    }
}

public struct TileCoordinate: Hashable, Sendable {
    public let x: Int32
    public let y: Int32
    public let level: UInt16

    public init(x: Int32, y: Int32, level: UInt16 = 0) {
        self.x = x
        self.y = y
        self.level = level
    }
}

public struct RasterSnapshot: Equatable, Sendable {
    // --- [CONSTANTS]

    public static let tileDimension = 256

    // --- [PROPERTIES]

    public let pixelWidth: Int
    public let pixelHeight: Int
    public let bytesPerPixel: Int
    private var tiles: [TileCoordinate: Data]

    public init(pixelWidth: Int, pixelHeight: Int, bytesPerPixel: Int = 4, tiles: [TileCoordinate: Data] = [:]) {
        self.pixelWidth = max(pixelWidth, 0)
        self.pixelHeight = max(pixelHeight, 0)
        self.bytesPerPixel = max(bytesPerPixel, 1)
        self.tiles = tiles
    }

    // --- [OPERATIONS]

    public var storedTileCount: Int {
        tiles.count
    }

    public var dirtyCoordinates: [TileCoordinate] {
        Array(tiles.keys)
    }

    public func tile(at coordinate: TileCoordinate) -> Data? {
        tiles[coordinate]
    }

    public mutating func writeTile(_ data: Data, at coordinate: TileCoordinate) throws(ImagingError) {
        let (tileArea, areaOverflow) = Self.tileDimension.multipliedReportingOverflow(by: Self.tileDimension)
        let (maxBytes, bytesOverflow) = tileArea.multipliedReportingOverflow(by: bytesPerPixel)
        guard !areaOverflow, !bytesOverflow else {
            throw ImagingError(subject: "RasterSnapshot", reason: .invalidTilePayload(byteCount: data.count, maxBytes: Int.max))
        }
        guard data.count <= maxBytes else {
            throw ImagingError(subject: "RasterSnapshot", reason: .invalidTilePayload(byteCount: data.count, maxBytes: maxBytes))
        }
        tiles[coordinate] = data
    }

    public mutating func removeTile(at coordinate: TileCoordinate) {
        tiles.removeValue(forKey: coordinate)
    }

    public func merging(_ newer: Self) -> Self {
        Self(
            pixelWidth: max(pixelWidth, newer.pixelWidth),
            pixelHeight: max(pixelHeight, newer.pixelHeight),
            bytesPerPixel: bytesPerPixel,
            tiles: tiles.merging(newer.tiles) { _, incoming in incoming },
        )
    }

    public func cropped(to pixelRect: CGRect) -> Self {
        guard pixelRect.isFiniteNonEmpty else {
            return Self(pixelWidth: 0, pixelHeight: 0, bytesPerPixel: bytesPerPixel)
        }
        let tileSide = CGFloat(Self.tileDimension)
        let kept = tiles.filter { coordinate, _ in
            let tileRect = CGRect(
                x: CGFloat(coordinate.x) * tileSide,
                y: CGFloat(coordinate.y) * tileSide,
                width: tileSide,
                height: tileSide,
            )
            return tileRect.intersects(pixelRect)
        }
        let roundedWidth = pixelRect.width.rounded(.up)
        let roundedHeight = pixelRect.height.rounded(.up)
        let maxInt = CGFloat(Int.max)
        return Self(
            pixelWidth: roundedWidth < maxInt ? max(Int(roundedWidth), 0) : Int.max,
            pixelHeight: roundedHeight < maxInt ? max(Int(roundedHeight), 0) : Int.max,
            bytesPerPixel: bytesPerPixel,
            tiles: kept,
        )
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

public final class RasterCache: Sendable {
    // --- [CONSTANTS]

    public static let maxEditBakeDimension = 2_560
    public static let defaultFrameTTL: UInt64 = 90
    public static let defaultIdleDuration: Duration = .seconds(3)

    // --- [MODELS]

    private struct CacheEntry {
        let texture: any MTLTexture
        let pinned: Bool
        var lastFrame: UInt64
        var lastElapsed: Duration
    }

    private struct InFlightPrepare {
        let key: RasterCacheKey
        let pinned: Bool
        var invalidated = false
    }

    private struct CacheState {
        var currentFrame: UInt64 = 0
        var entries: OrderedDictionary<RasterCacheKey, CacheEntry> = [:]
        var inFlightPrepares: [UUID: InFlightPrepare] = [:]
    }

    // --- [STATE]

    private let frameTTL: UInt64
    private let idleDuration: Duration
    private let maxEntriesPerTier: Int
    private let elapsed: @Sendable () -> Duration
    private let state = Mutex(CacheState())
    private let pressure = PressureSubscription()

    public init<C: Clock<Duration>>(
        frameTTL: UInt64 = defaultFrameTTL,
        idleDuration: Duration = defaultIdleDuration,
        maxEntriesPerTier: Int = 64,
        clock: C = ContinuousClock(),
    ) {
        let start = clock.now
        self.frameTTL = max(frameTTL, 1)
        self.idleDuration = idleDuration
        self.maxEntriesPerTier = max(maxEntriesPerTier, 1)
        self.elapsed = { start.duration(to: clock.now) }
    }

    // --- [LOOKUPS]

    public var count: Int {
        state.withLock { held in held.entries.count }
    }

    public func count(in tier: CacheTier) -> Int {
        state.withLock { held in
            held.entries.keys.count { key in key.tier == tier }
        }
    }

    public func texture(for key: RasterCacheKey) -> (any MTLTexture)? {
        let now = elapsed()
        return state.withLock { held in
            Self.touchEntry(for: key, now: now, in: &held)
        }
    }

    // --- [POPULATION]

    public func prepare(
        _ key: RasterCacheKey,
        pinned: Bool = false,
        commit: () async throws(ImagingError) -> any MTLTexture,
    ) async throws(ImagingError) -> any MTLTexture {
        if let existing = texture(for: key) {
            return existing
        }
        let token = UUID()
        state.withLock { held in
            held.inFlightPrepares[token] = InFlightPrepare(key: key, pinned: pinned)
        }
        let outcome = await Result { () async throws(ImagingError) in
            try await commit()
        }
        let now = elapsed()
        let maxPerTier = maxEntriesPerTier
        return try state.withLock { held throws(ImagingError) -> any MTLTexture in
            let prepareState = held.inFlightPrepares.removeValue(forKey: token)
            let committedTexture = try outcome.get()
            guard prepareState?.invalidated == false else {
                return committedTexture
            }
            if let existing = Self.touchEntry(for: key, now: now, in: &held) {
                return existing
            }
            Self.insertEntry(committedTexture, for: key, pinned: pinned, now: now, in: &held, maxPerTier: maxPerTier)
            return committedTexture
        }
    }

    public func buildLanczosPyramid(
        from source: CIImage,
        identifier: String,
        generation: UInt64,
        levels: Int,
        using queue: ImagingQueue,
    ) async throws(ImagingError) -> [any MTLTexture] {
        guard levels > 0 else {
            throw ImagingError(subject: "LanczosPyramid", reason: .invalidDimension(width: 0, height: 0))
        }
        let (_, baseWidth, baseHeight) = try source.extent.finitePixelExtent(subject: "LanczosPyramid")
        let levelCap = min(levels, Int.bitWidth - 1)
        let descriptors: [(level: Int, width: Int, height: Int, scale: Double)] = (0..<levelCap).compactMap { level in
            let width = max(1, baseWidth >> level)
            let height = max(1, baseHeight >> level)
            guard level == 0 || width > 1 || height > 1 else { return nil }
            let divisor = Double(1 << level)
            return (level, width, height, 1.0 / divisor)
        }
        var results: [any MTLTexture] = []
        results.reserveCapacity(descriptors.count)
        for descriptor in descriptors {
            let key = RasterCacheKey(tier: .lanczosPyramid, identifier: identifier, generation: generation, level: descriptor.level)
            let texture = try await prepare(key) { () async throws(ImagingError) in
                let scaled: CIImage
                if descriptor.level == 0 {
                    scaled = source
                } else {
                    let lanczos = CIFilter.lanczosScaleTransform()
                    lanczos.inputImage = source
                    lanczos.scale = Float(descriptor.scale)
                    lanczos.aspectRatio = 1.0
                    scaled = lanczos.outputImage ?? source
                }
                let target = try queue.makeTexture(width: descriptor.width, height: descriptor.height, role: .working)
                let targetBounds = CGRect(x: 0, y: 0, width: descriptor.width, height: descriptor.height)
                _ = try await queue.render(scaled, to: target, bounds: targetBounds, role: .working)
                return target
            }
            results.append(texture)
        }
        return results
    }

    public func bakeEdit(
        _ image: CIImage,
        identifier: String,
        generation: UInt64,
        using queue: ImagingQueue,
    ) async throws(ImagingError) -> any MTLTexture {
        let (_, width, height) = try image.extent.finitePixelExtent(subject: "EditBake")
        let key = RasterCacheKey(tier: .editBake, identifier: identifier, generation: generation)
        return try await prepare(key) { () async throws(ImagingError) in
            let longest = max(width, height)
            let scale: CGFloat = longest > Self.maxEditBakeDimension ? CGFloat(Self.maxEditBakeDimension) / CGFloat(longest) : 1
            let targetWidth = max(1, Int((CGFloat(width) * scale).rounded()))
            let targetHeight = max(1, Int((CGFloat(height) * scale).rounded()))
            let prepared =
                scale < 1
                ? image.transformed(by: CGAffineTransform(scaleX: scale, y: scale), highQualityDownsample: true)
                : image
            let texture = try queue.makeTexture(width: targetWidth, height: targetHeight, role: .intermediate)
            let bounds = CGRect(x: prepared.extent.minX, y: prepared.extent.minY, width: CGFloat(targetWidth), height: CGFloat(targetHeight))
            _ = try await queue.render(prepared, to: texture, bounds: bounds, role: .intermediate)
            return texture
        }
    }

    public func store(_ texture: any MTLTexture, for key: RasterCacheKey, pinned: Bool = false) {
        let now = elapsed()
        let maxPerTier = maxEntriesPerTier
        state.withLock { held in
            Self.insertEntry(texture, for: key, pinned: pinned, now: now, in: &held, maxPerTier: maxPerTier)
        }
    }

    // --- [EVICTION]

    @discardableResult
    public func advanceFrame() -> Int {
        sweep(advancingFrame: true)
    }

    @discardableResult
    public func sweepExpired() -> Int {
        sweep(advancingFrame: false)
    }

    @discardableResult
    package func applyMemoryPressure(_ level: SystemPressure.MemoryLevel) -> Int {
        guard level.contains(.critical) || level.contains(.warning) else { return 0 }
        return state.withLock { held in
            let initialCount = held.entries.count
            held.entries.removeAll { key, entry in
                !Self.shouldRetain(tier: key.tier, pinned: entry.pinned, under: level)
            }
            for (token, entry) in held.inFlightPrepares where !Self.shouldRetain(tier: entry.key.tier, pinned: entry.pinned, under: level) {
                held.inFlightPrepares[token]?.invalidated = true
            }
            return initialCount - held.entries.count
        }
    }

    public func observeSystemPressure() {
        observePressure(SystemPressure.levels(from: SystemPressure.changes()))
    }

    @discardableResult
    package func observePressure<S: AsyncSequence<SystemPressure.MemoryLevel, Never> & Sendable>(_ levels: S) -> Task<Void, Never> {
        pressure.observe(levels) { [weak self] level in
            self?.applyMemoryPressure(level)
        }
    }

    public func stopObservingPressure() {
        pressure.stop()
    }

    public func invalidate(identifier: String, tier: CacheTier? = nil) {
        state.withLock { held in
            held.entries.removeAll { key, _ in
                key.identifier == identifier && (tier == nil || key.tier == tier)
            }
            for (token, entry) in held.inFlightPrepares where entry.key.identifier == identifier && (tier == nil || entry.key.tier == tier) {
                held.inFlightPrepares[token]?.invalidated = true
            }
        }
    }

    // --- [CACHE_MAINTENANCE]

    private static func touchEntry(for key: RasterCacheKey, now: Duration, in held: inout CacheState) -> (any MTLTexture)? {
        guard var entry = held.entries.removeValue(forKey: key) else { return nil }
        entry.lastFrame = held.currentFrame
        entry.lastElapsed = now
        held.entries[key] = entry
        return entry.texture
    }

    private static func insertEntry(
        _ texture: any MTLTexture,
        for key: RasterCacheKey,
        pinned: Bool,
        now: Duration,
        in held: inout CacheState,
        maxPerTier: Int,
    ) {
        held.entries.removeValue(forKey: key)
        held.entries[key] = CacheEntry(texture: texture, pinned: pinned, lastFrame: held.currentFrame, lastElapsed: now)
        trimTier(key.tier, in: &held, maxPerTier: maxPerTier)
    }

    private static func shouldRetain(tier: CacheTier, pinned: Bool, under level: SystemPressure.MemoryLevel) -> Bool {
        switch (level.contains(.critical), level.contains(.warning)) {
            case (true, _): pinned
            case (false, true): pinned || (tier != .viewportLayer && tier != .postCrop)
            case (false, false): true
        }
    }

    private func sweep(advancingFrame: Bool) -> Int {
        let now = elapsed()
        let ttl = frameTTL
        let idle = idleDuration
        return state.withLock { held in
            if advancingFrame { held.currentFrame += 1 }
            let currentFrame = held.currentFrame
            let before = held.entries.count
            held.entries.removeAll { _, entry in
                !entry.pinned && (currentFrame - entry.lastFrame >= ttl || now - entry.lastElapsed >= idle)
            }
            return before - held.entries.count
        }
    }

    private static func trimTier(_ tier: CacheTier, in held: inout CacheState, maxPerTier: Int) {
        var excess = held.entries.keys.count { key in key.tier == tier } - maxPerTier
        guard excess > 0 else { return }
        held.entries.removeAll { key, entry in
            guard excess > 0, key.tier == tier, !entry.pinned else { return false }
            excess -= 1
            return true
        }
    }
}
