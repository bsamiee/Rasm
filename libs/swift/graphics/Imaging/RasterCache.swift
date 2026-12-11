public import CoreGraphics
@unsafe @preconcurrency public import CoreImage
internal import CoreImage.CIFilterBuiltins
public import Errors
public import Foundation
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

    public mutating func writeTile(_ data: Data, at coordinate: TileCoordinate) throws(DomainError<ImagingReason>) {
        let (tileArea, areaOverflow) = Self.tileDimension.multipliedReportingOverflow(by: Self.tileDimension)
        let (maxBytes, bytesOverflow) = tileArea.multipliedReportingOverflow(by: bytesPerPixel)
        guard !areaOverflow, !bytesOverflow else {
            throw DomainError<ImagingReason>(subject: "RasterSnapshot", reason: .invalidInput("tile capacity exceeds representable byte count"))
        }
        guard data.count <= maxBytes else {
            throw DomainError<ImagingReason>(subject: "RasterSnapshot", reason: .invalidInput("tile payload of \(data.count) bytes exceeds \(maxBytes) bytes"))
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

    private struct CacheEntry: Sendable {
        let texture: any MTLTexture
        let pinned: Bool
        var lastFrame: UInt64
        var lastElapsed: Duration
    }

    private struct InFlightPrepare: Sendable {
        let token: UUID
        var pinned: Bool
        let task: Task<Result<any MTLTexture, DomainError<ImagingReason>>, Never>
    }

    private enum Preparation: Sendable {
        case cached(any MTLTexture)
        case pending(Task<Result<any MTLTexture, DomainError<ImagingReason>>, Never>)
    }

    private struct CacheState {
        var currentFrame: UInt64 = 0
        var entries: [CacheTier: OrderedDictionary<RasterCacheKey, CacheEntry>] = [:]
        var inFlightPrepares: [RasterCacheKey: InFlightPrepare] = [:]

        var count: Int { entries.values.reduce(0) { count, tier in count + tier.count } }

        mutating func removeEntries(where predicate: (RasterCacheKey, CacheEntry) -> Bool) {
            for tier in CacheTier.allCases {
                entries[tier]?.removeAll { key, value in predicate(key, value) }
            }
        }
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
        pressurePolicy: PressurePolicy = .manual,
    ) {
        let start = clock.now
        self.frameTTL = max(frameTTL, 1)
        self.idleDuration = idleDuration
        self.maxEntriesPerTier = max(maxEntriesPerTier, 1)
        self.elapsed = { start.duration(to: clock.now) }
        switch pressurePolicy {
            case .manual: break
            case .automatic: observeSystemPressure()
        }
    }

    // --- [LOOKUPS]

    public var count: Int {
        state.withLock { held in held.count }
    }

    public func count(in tier: CacheTier) -> Int {
        state.withLock { held in
            held.entries[tier]?.count ?? 0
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
        commit: @escaping @Sendable () async throws(DomainError<ImagingReason>) -> any MTLTexture,
    ) async throws(DomainError<ImagingReason>) -> any MTLTexture {
        try checkImagingCancellation(subject: key.identifier)
        let now = elapsed()
        let preparation: Preparation = state.withLock { held in
            if let existing = Self.touchEntry(for: key, now: now, in: &held) {
                return .cached(existing)
            }
            if var existing = held.inFlightPrepares[key] {
                existing.pinned = existing.pinned || pinned
                held.inFlightPrepares[key] = existing
                return .pending(existing.task)
            }
            let token = UUID()
            let task = Task { () -> Result<any MTLTexture, DomainError<ImagingReason>> in
                let outcome: Result<any MTLTexture, DomainError<ImagingReason>>
                do throws(DomainError<ImagingReason>) {
                    outcome = .success(try await commit())
                } catch {
                    outcome = .failure(error)
                }
                return finishPrepare(outcome, key: key, token: token)
            }
            held.inFlightPrepares[key] = InFlightPrepare(token: token, pinned: pinned, task: task)
            return .pending(task)
        }
        switch preparation {
            case .cached(let texture):
                return texture
            case .pending(let task):
                let outcome = await task.value
                try checkImagingCancellation(subject: key.identifier)
                return try outcome.get()
        }
    }

    private func finishPrepare(
        _ outcome: Result<any MTLTexture, DomainError<ImagingReason>>,
        key: RasterCacheKey,
        token: UUID,
    ) -> Result<any MTLTexture, DomainError<ImagingReason>> {
        let now = elapsed()
        let resolved: (any MTLTexture)? = state.withLock { held in
            guard let pending = held.inFlightPrepares[key], pending.token == token else { return nil }
            held.inFlightPrepares.removeValue(forKey: key)
            guard case .success(let texture) = outcome else { return nil }
            if let existing = Self.touchEntry(for: key, now: now, in: &held) {
                return existing
            }
            Self.insertEntry(texture, for: key, pinned: pending.pinned, now: now, in: &held, maxPerTier: maxEntriesPerTier)
            return texture
        }
        return resolved.map(Result.success) ?? outcome
    }

    public func buildLanczosPyramid(
        from source: CIImage,
        identifier: String,
        generation: UInt64,
        levels: Int,
        using queue: ImagingQueue,
    ) async throws(DomainError<ImagingReason>) -> [any MTLTexture] {
        guard levels > 0 else {
            throw DomainError<ImagingReason>(subject: "LanczosPyramid", reason: .invalidInput("level count \(levels) must be positive"))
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
            let texture = try await prepare(key) { () async throws(DomainError<ImagingReason>) in
                let lanczos = descriptor.level == 0 ? nil : CIFilter.lanczosScaleTransform()
                lanczos?.inputImage = source
                lanczos?.scale = Float(descriptor.scale)
                lanczos?.aspectRatio = 1.0
                let scaled = lanczos?.outputImage ?? source
                let target = try queue.makeTexture(width: descriptor.width, height: descriptor.height, role: .working)
                let targetBounds = CGRect(x: scaled.extent.minX, y: scaled.extent.minY, width: CGFloat(descriptor.width), height: CGFloat(descriptor.height))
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
    ) async throws(DomainError<ImagingReason>) -> any MTLTexture {
        let (_, width, height) = try image.extent.finitePixelExtent(subject: "EditBake")
        let key = RasterCacheKey(tier: .editBake, identifier: identifier, generation: generation)
        return try await prepare(key) { () async throws(DomainError<ImagingReason>) in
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
        let now = elapsed()
        return state.withLock { held in
            held.currentFrame &+= 1
            return evictExpired(in: &held, now: now)
        }
    }

    @discardableResult
    public func sweepExpired() -> Int {
        let now = elapsed()
        return state.withLock { held in evictExpired(in: &held, now: now) }
    }

    @discardableResult
    public func applyMemoryPressure(_ level: MemoryPressure) -> Int {
        state.withLock { held in
            let initialCount = held.count
            held.removeEntries { key, entry in
                !Self.shouldRetain(tier: key.tier, pinned: entry.pinned, under: level)
            }
            held.inFlightPrepares = held.inFlightPrepares.filter { key, entry in
                Self.shouldRetain(tier: key.tier, pinned: entry.pinned, under: level)
            }
            return initialCount - held.count
        }
    }

    public func observeSystemPressure() {
        observePressure(MemoryPressure.systemLevels())
    }

    @discardableResult
    public func observePressure<S: AsyncSequence<MemoryPressure, Never> & Sendable>(_ levels: S) -> Task<Void, Never> {
        pressure.observe(levels) { [weak self] level in
            self?.applyMemoryPressure(level)
        }
    }

    public func stopObservingPressure() {
        pressure.stop()
    }

    public func invalidate(identifier: String, tier: CacheTier? = nil) {
        state.withLock { held in
            held.removeEntries { key, _ in
                key.identifier == identifier && (tier == nil || key.tier == tier)
            }
            held.inFlightPrepares = held.inFlightPrepares.filter { key, _ in
                key.identifier != identifier || (tier != nil && key.tier != tier)
            }
        }
    }

    // --- [CACHE_MAINTENANCE]

    private static func touchEntry(for key: RasterCacheKey, now: Duration, in held: inout CacheState) -> (any MTLTexture)? {
        guard var entry = held.entries[key.tier]?.removeValue(forKey: key) else { return nil }
        entry.lastFrame = held.currentFrame
        entry.lastElapsed = now
        held.entries[key.tier, default: [:]][key] = entry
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
        held.entries[key.tier, default: [:]].removeValue(forKey: key)
        held.entries[key.tier, default: [:]][key] = CacheEntry(texture: texture, pinned: pinned, lastFrame: held.currentFrame, lastElapsed: now)
        trimTier(key.tier, in: &held, maxPerTier: maxPerTier)
    }

    private static func shouldRetain(tier: CacheTier, pinned: Bool, under level: MemoryPressure) -> Bool {
        switch level {
            case .critical: pinned
            case .warning: pinned || (tier != .viewportLayer && tier != .postCrop)
        }
    }

    private func evictExpired(in held: inout CacheState, now: Duration) -> Int {
        let currentFrame = held.currentFrame
        let before = held.count
        held.removeEntries { _, entry in
            !entry.pinned && (currentFrame &- entry.lastFrame >= frameTTL || now - entry.lastElapsed >= idleDuration)
        }
        return before - held.count
    }

    private static func trimTier(_ tier: CacheTier, in held: inout CacheState, maxPerTier: Int) {
        guard let entries = held.entries[tier] else { return }
        let excess = entries.count - maxPerTier
        guard excess > 0 else { return }
        let evicted = Set(entries.lazy.filter { entry in !entry.value.pinned }.prefix(excess).map(\.key))
        held.entries[tier]?.removeAll { key, _ in evicted.contains(key) }
    }
}
