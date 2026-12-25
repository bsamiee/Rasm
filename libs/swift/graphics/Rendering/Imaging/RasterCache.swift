internal import Algorithms
internal import AsyncAlgorithms
internal import Concurrency
internal import Containers
public import CoreGraphics
@unsafe @preconcurrency public import CoreImage
internal import CoreImage.CIFilterBuiltins
public import Foundation
public import Host
internal import IOSurface
public import ImageIO
internal import ImagingLayout
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

public enum CacheTier: CaseIterable, Hashable, Sendable {
    case lanczosPyramid
    case editBake
    case viewportLayer
    case postCrop
}

public struct RasterCacheKey: Hashable, Sendable {
    public let tier: CacheTier
    public let color: PixelContract?
    fileprivate let revision: RasterRevision.ID
    fileprivate let level: Int
    fileprivate let device: ObjectIdentifier

    public init(tier: CacheTier, revision: RasterRevision, on device: any MTLDevice, color: PixelContract? = nil) { self.init(tier: tier, revision: revision.id, on: device, color: color, level: 0) }

    fileprivate init(tier: CacheTier, revision: RasterRevision.ID, on device: any MTLDevice, color: PixelContract?, level: Int) {
        self.tier = tier
        self.color = color
        self.revision = revision
        self.level = level
        self.device = ObjectIdentifier(device)
    }
}

public struct RasterRevision: Hashable, Sendable {
    fileprivate struct ID: Hashable, Sendable {
        let value: UUID
        let level: UInt16

        init(value: UUID, level: UInt16 = 0) {
            self.value = value
            self.level = level
        }
    }

    fileprivate let id: ID
    public let bounds: CGRect
    public let colorSpace: CGColorSpace?
    private let metadataPacket: Data?
    let layout: StreamingPixelLayout
    private let renderRegion: @Sendable (CGRect) -> CIImage

    public init(_ image: CIImage, metadata: CGImageMetadata? = nil, layout: StreamingPixelLayout? = nil, colorSpace: CGColorSpace? = nil) throws(RenderingError) {
        let (bounds, _, _) = try image.extent.finitePixelExtent()
        self.init(id: ID(value: UUID()), bounds: bounds, colorSpace: colorSpace ?? image.colorSpace, layout: layout ?? (image.contentHeadroom > 1 ? .rgba16Float : .rgba8), metadata: metadata) {
            region in image.cropped(to: region)
        }
    }

    public init(_ image: CGImage) {
        let source = CIImage(cgImage: image)
        let layout: StreamingPixelLayout = source.contentHeadroom > 1 || image.bitsPerComponent > 8 ? .rgba16Float : .rgba8
        self.init(id: ID(value: UUID()), bounds: source.extent, colorSpace: image.colorSpace, layout: layout) { source.cropped(to: $0) }
    }

    fileprivate init(id: ID, bounds: CGRect, colorSpace: CGColorSpace?, layout: StreamingPixelLayout, metadata: CGImageMetadata? = nil, renderRegion: @escaping @Sendable (CGRect) -> CIImage) {
        self.id = id
        self.bounds = bounds
        self.colorSpace = colorSpace
        self.layout = layout
        metadataPacket = metadata.flatMap { CGImageMetadataCreateXMPData($0, nil) as Data? }
        self.renderRegion = renderRegion
    }

    public var metadata: CGImageMetadata? { metadataPacket.flatMap { CGImageMetadataCreateFromXMPData($0 as CFData) } }

    public static func == (left: Self, right: Self) -> Bool { left.id == right.id }

    public func hash(into hasher: inout Hasher) { hasher.combine(id) }

    public func image(in region: CGRect? = nil) -> CIImage {
        switch pixelBounds(in: region) {
        case let clipped where clipped.hasFinitePixels:
            let image = renderRegion(clipped)
            return image.extent == clipped ? image : image.composited(over: CIImage(color: .clear).cropped(to: clipped))
        default: return .empty()
        }
    }

    func pixelBounds(in region: CGRect?) -> CGRect { region.map { $0.hasFinitePixels ? bounds.intersection($0.integral) : .null } ?? bounds }
}

@MemberwiseInit(.public) public struct TileCoordinate: Hashable, Sendable {
    public let x: Int32
    public let y: Int32
    public var level: UInt16 = 0

    fileprivate var topLeftOrigin: (x: Int, y: Int) { (Int(x) * RasterSnapshot.tileDimension, Int(y) * RasterSnapshot.tileDimension) }
}

public struct RasterSnapshot: Equatable, Sendable {
    public enum Patch: Sendable {
        case replace(Data)
        case clear
    }

    private struct Tile: Equatable, Sendable {
        let data: Data
        let topLeftCoverage: [CGRect]

        static func == (left: Self, right: Self) -> Bool {
            switch (left.data == right.data, left.topLeftCoverage == right.topLeftCoverage) {
            case (false, _): return false
            case (true, true): return true
            case (true, false):
                let sharedArea = left.topLeftCoverage.reduce(CGFloat.zero) { area, bounds in
                    right.topLeftCoverage.reduce(area) { area, other in
                        let intersection = bounds.intersection(other)
                        return intersection.isNull ? area : area + intersection.width * intersection.height
                    }
                }
                return [left.topLeftCoverage, right.topLeftCoverage].allSatisfy { rectangles in sharedArea == rectangles.reduce(CGFloat.zero) { area, rect in area + rect.width * rect.height } }
            }
        }
    }

    private struct TileSlice: Sendable {
        let coordinate: TileCoordinate
        let source: CGRect
        let destination: CGRect
        let data: Data
    }

    public static let tileDimension = 256
    public let pixelWidth: Int
    public let pixelHeight: Int
    public let pixelFormat: MTLPixelFormat
    public let bytesPerPixel: Int
    public let colorSpace: CGColorSpace?
    private let revisionID: UUID
    private let tiles: [TileCoordinate: Tile]

    public init(pixelWidth: Int, pixelHeight: Int, pixelFormat: MTLPixelFormat = .rgba8Unorm, colorSpace: CGColorSpace? = nil, tiles: [TileCoordinate: Data] = [:]) throws(RenderingError) {
        switch PixelLayout(format: pixelFormat, options: []).block {
        case let layout where pixelWidth >= 0 && pixelHeight >= 0 && layout.width == 1 && layout.height == 1:
            let space = colorSpace ?? CGColorSpace(name: pixelFormat == .rgba16Float || pixelFormat == .rgba32Float ? CGColorSpace.extendedLinearDisplayP3 : CGColorSpace.sRGB)
            let snapshot = Self(width: pixelWidth, height: pixelHeight, format: pixelFormat, bytesPerPixel: layout.bytes, colorSpace: space, tiles: [:])
            self = try snapshot.applying(tiles.mapValues(Patch.replace))
        default: throw .unmet(.parameters)
        }
    }

    private init(width: Int, height: Int, format: MTLPixelFormat, bytesPerPixel: Int, colorSpace: CGColorSpace?, tiles: [TileCoordinate: Tile]) {
        self.pixelWidth = width
        self.pixelHeight = height
        self.pixelFormat = format
        self.bytesPerPixel = bytesPerPixel
        self.colorSpace = colorSpace
        self.tiles = tiles
        revisionID = UUID()
    }

    public var storedTileCount: Int { tiles.count }

    public var dirtyCoordinates: [TileCoordinate] { Array(tiles.keys) }

    private func extent(at level: UInt16) -> (width: Int, height: Int) { (min(pixelWidth, max(1, pixelWidth >> level)), min(pixelHeight, max(1, pixelHeight >> level))) }

    private func payloadRectangles(byteCount: Int) -> [CGRect] {
        let dimension = Self.tileDimension
        let (rows, trailingBytes) = byteCount.quotientAndRemainder(dividingBy: dimension * bytesPerPixel)
        return [CGRect(x: 0, y: 0, width: dimension, height: rows), CGRect(x: 0, y: rows, width: trailingBytes / bytesPerPixel, height: 1)].filter(\.hasFinitePixels)
    }

    public func tile(at coordinate: TileCoordinate) -> Data? { tiles[coordinate]?.data }

    public static func == (left: Self, right: Self) -> Bool {
        left.revisionID == right.revisionID
            || (left.pixelWidth == right.pixelWidth && left.pixelHeight == right.pixelHeight && left.pixelFormat == right.pixelFormat && left.colorSpace == right.colorSpace
                && left.tiles == right.tiles)
    }

    // --- [RENDERING]

    public func revision(at level: UInt16 = 0) throws(RenderingError) -> RasterRevision {
        let format: CIFormat =
            switch pixelFormat.bitmapFormat {
            case let format?: format
            case nil: throw .unmet(.pixelFormat(pixelFormat))
            }
        let size = extent(at: level)
        let (bounds, _, _) = try CGRect(x: 0, y: 0, width: size.width, height: size.height).finitePixelExtent()
        let layout: StreamingPixelLayout =
            switch format {
            case .A8, .R8, .RG8, .RGBA8, .BGRA8: .rgba8
            default: .rgba16Float
            }
        return RasterRevision(id: .init(value: revisionID, level: level), bounds: bounds, colorSpace: colorSpace, layout: layout) { region in
            let topLeftToImage = CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: bounds.maxY)
            let topLeftRegion = region.applying(topLeftToImage)
            let fragments = tiles(in: topLeftRegion, level: level).flatMap { coordinate, tile in tileImages(tile, at: coordinate, within: topLeftRegion, intoImage: topLeftToImage, format: format) }
            let clear = CIImage(color: .clear).cropped(to: region)
            return fragments.isEmpty ? clear : Self.composite(fragments[...]).composited(over: clear)
        }
    }

    private func tiles(in topLeftRegion: CGRect, level: UInt16) -> [(TileCoordinate, Tile)] {
        let dimension = CGFloat(Self.tileDimension)
        let firstColumn = Int32(exactly: floor(topLeftRegion.minX / dimension))
        let lastColumn = Int32(exactly: ceil(topLeftRegion.maxX / dimension) - 1)
        let firstRow = Int32(exactly: floor(topLeftRegion.minY / dimension))
        let lastRow = Int32(exactly: ceil(topLeftRegion.maxY / dimension) - 1)
        return switch (firstColumn, lastColumn, firstRow, lastRow) {
        case (let left?, let right?, let top?, let bottom?) where right >= left && bottom >= top && Double(Int(right) - Int(left) + 1) * Double(Int(bottom) - Int(top) + 1) < Double(tiles.count):
            product(top...bottom, left...right).compactMap { y, x in
                let coordinate = TileCoordinate(x: x, y: y, level: level)
                return tiles[coordinate].map { (coordinate, $0) }
            }
        default: tiles.compactMap { coordinate, tile in coordinate.level == level ? (coordinate, tile) : nil }
        }
    }

    private func tileImages(_ tile: Tile, at coordinate: TileCoordinate, within topLeftRegion: CGRect, intoImage topLeftToImage: CGAffineTransform, format: CIFormat) -> [CIImage] {
        let (x, y) = coordinate.topLeftOrigin
        let tileToImage = CGAffineTransform(translationX: CGFloat(x), y: CGFloat(y)).concatenating(topLeftToImage)
        let tileRegion = topLeftRegion.offsetBy(dx: -CGFloat(x), dy: -CGFloat(y))
        let visible = tile.topLeftCoverage.map { $0.intersection(tileRegion) }.filter(\.hasFinitePixels)
        return visible.isEmpty
            ? []
            : payloadRectangles(byteCount: tile.data.count).flatMap { fragment -> [CIImage] in
                let clips = visible.map { $0.intersection(fragment) }.filter(\.hasFinitePixels)
                switch clips.first {
                case nil: return []
                case .some:
                    let destination = fragment.applying(tileToImage)
                    let offset = Int(fragment.minY) * Self.tileDimension * bytesPerPixel
                    let stride = Int(fragment.width) * bytesPerPixel
                    let bytes = tile.data.dropFirst(offset).prefix(stride * Int(fragment.height))
                    let bitmap = CIImage(bitmapData: bytes, bytesPerRow: stride, size: destination.size, format: format, colorSpace: colorSpace).transformed(
                        by: CGAffineTransform(translationX: destination.minX, y: destination.minY))
                    return clips.map { bitmap.cropped(to: $0.applying(tileToImage)) }
                }
            }
    }

    private static func composite(_ images: ArraySlice<CIImage>) -> CIImage {
        switch images.count {
        case 0: return .empty()
        case 1: return images[images.startIndex]
        default:
            let middle = images.startIndex + images.count / 2
            return composite(images[..<middle]).composited(over: composite(images[middle...]))
        }
    }

    // --- [PATCHING]

    public func applying(_ patches: [TileCoordinate: Patch]) throws(RenderingError) -> Self {
        let replacements = try patches.map { coordinate, patch throws(RenderingError) -> (TileCoordinate, Tile?) in
            let data: Data? =
                switch patch {
                case .replace(let payload): payload
                case .clear: nil
                }
            let bounds = try validatedTileBounds(data, at: coordinate)
            let tile = data.map { bytes in
                let coverage = payloadRectangles(byteCount: bytes.count).map { $0.intersection(bounds) }.filter(\.hasFinitePixels)
                return Tile(data: bytes, topLeftCoverage: coverage)
            }
            return (coordinate, tile)
        }
        let changes = replacements.filter { coordinate, tile in tiles[coordinate] != tile }
        switch changes.first {
        case nil: return self
        case .some:
            var updated = tiles
            changes.forEach { coordinate, tile in updated[coordinate] = tile }
            return Self(width: pixelWidth, height: pixelHeight, format: pixelFormat, bytesPerPixel: bytesPerPixel, colorSpace: colorSpace, tiles: updated)
        }
    }

    public func merging(_ topLeftAligned: Self) throws(RenderingError) -> Self {
        let width = max(pixelWidth, topLeftAligned.pixelWidth)
        let height = max(pixelHeight, topLeftAligned.pixelHeight)
        return switch (pixelFormat == topLeftAligned.pixelFormat, colorSpace == topLeftAligned.colorSpace) {
        case (true, true) where width == pixelWidth && height == pixelHeight && topLeftAligned.tiles.allSatisfy({ tiles[$0.key] == $0.value }): self
        case (true, true):
            Self(width: width, height: height, format: pixelFormat, bytesPerPixel: bytesPerPixel, colorSpace: colorSpace, tiles: tiles.merging(topLeftAligned.tiles) { _, incoming in incoming })
        default: throw .unmet(pixelFormat == topLeftAligned.pixelFormat ? .parameters : .pixelFormat(pixelFormat))
        }
    }

    private func validatedTileBounds(_ data: Data?, at coordinate: TileCoordinate) throws(RenderingError) -> CGRect {
        let dimensions = extent(at: coordinate.level)
        let (x, y) = coordinate.topLeftOrigin
        let count = data?.count ?? 0
        let capacity = Self.tileDimension * Self.tileDimension * bytesPerPixel
        return switch count {
        case _ where !(0..<dimensions.width).contains(x) || !(0..<dimensions.height).contains(y): throw .unmet(.region)
        case (capacity + 1)...: throw .unmet(.capacity(count, limit: capacity))
        case _ where !count.isMultiple(of: bytesPerPixel): throw .unmet(.parameters)
        default: CGRect(x: 0, y: 0, width: min(Self.tileDimension, dimensions.width - x), height: min(Self.tileDimension, dimensions.height - y))
        }
    }

    // --- [CROPPING]

    public func cropped(to topLeftPixelRect: CGRect) -> Self {
        let image = CGRect(x: 0, y: 0, width: pixelWidth, height: pixelHeight)
        let clipped = topLeftPixelRect.hasFinitePixels ? topLeftPixelRect.intersection(image).integral : .null
        return switch clipped {
        case image: self
        case let area where area.hasFinitePixels: cropped(overlap: area)
        default: empty()
        }
    }

    private func cropped(overlap: CGRect) -> Self {
        let left = Int(exactly: overlap.minX) ?? pixelWidth
        let top = Int(exactly: overlap.minY) ?? pixelHeight
        let right = Int(exactly: overlap.maxX) ?? pixelWidth
        let bottom = Int(exactly: overlap.maxY) ?? pixelHeight
        let bounds = (x: left..<right, y: top..<bottom)
        let output = empty(width: bounds.x.count, height: bounds.y.count)
        let levelBounds = Dictionary(
            uniqueKeysWithValues: Set(tiles.keys.map(\.level)).map { level in
                let original = extent(at: level)
                let dimensions = output.extent(at: level)
                let x = min(bounds.x.lowerBound >> level, original.width - dimensions.width)
                let y = min(bounds.y.lowerBound >> level, original.height - dimensions.height)
                return (level, CGRect(x: x, y: y, width: dimensions.width, height: dimensions.height))
            })
        let rowStride = Self.tileDimension * bytesPerPixel
        let tileSlices = tiles.lazy.flatMap { coordinate, tile in levelBounds[coordinate.level].map { crop in slices(from: tile, at: coordinate, crop: crop) } ?? [] }
        let rebased = Dictionary(grouping: tileSlices, by: \.coordinate).mapValues { fragments in
            let length = fragments.lazy.map { (Int($0.destination.maxY) - 1) * rowStride + Int($0.destination.maxX) * bytesPerPixel }.max() ?? 0
            var data = Data(count: length)
            unsafe data.withUnsafeMutableBytes { target in
                fragments.forEach { fragment in
                    let (width, height) = (Int(fragment.source.width) * bytesPerPixel, Int(fragment.source.height))
                    let sourceStart = Int(fragment.source.minY) * rowStride + Int(fragment.source.minX) * bytesPerPixel
                    let targetStart = Int(fragment.destination.minY) * rowStride + Int(fragment.destination.minX) * bytesPerPixel
                    let (runs, length) = width == rowStride ? (1, width * height) : (height, width)
                    unsafe fragment.data.withUnsafeBytes { source in
                        (0..<runs).forEach { run in
                            let bytes = unsafe source[(sourceStart + run * rowStride)...].prefix(length)
                            unsafe UnsafeMutableRawBufferPointer(rebasing: target[(targetStart + run * rowStride)...].prefix(length)).copyMemory(from: UnsafeRawBufferPointer(rebasing: bytes))
                        }
                    }
                }
            }
            return Tile(data: data, topLeftCoverage: fragments.map(\.destination))
        }
        return Self(width: output.pixelWidth, height: output.pixelHeight, format: pixelFormat, bytesPerPixel: bytesPerPixel, colorSpace: colorSpace, tiles: rebased)
    }

    private func slices(from tile: Tile, at coordinate: TileCoordinate, crop: CGRect) -> [TileSlice] {
        let dimension = Self.tileDimension
        let (x, y) = coordinate.topLeftOrigin
        let shift = CGPoint(x: CGFloat(x) - crop.minX, y: CGFloat(y) - crop.minY)
        let output = CGRect(origin: .zero, size: crop.size)
        return tile.topLeftCoverage.flatMap { bounds -> [TileSlice] in
            switch bounds.offsetBy(dx: shift.x, dy: shift.y).intersection(output) {
            case let overlap where overlap.hasFinitePixels:
                let columns = (Int(overlap.minX) / dimension)...((Int(overlap.maxX) - 1) / dimension)
                let rows = (Int(overlap.minY) / dimension)...((Int(overlap.maxY) - 1) / dimension)
                return product(rows, columns).map { row, column in
                    let bounds = CGRect(x: column * dimension, y: row * dimension, width: dimension, height: dimension)
                    let fragment = overlap.intersection(bounds)
                    return TileSlice(
                        coordinate: TileCoordinate(x: Int32(column), y: Int32(row), level: coordinate.level), source: fragment.offsetBy(dx: -shift.x, dy: -shift.y),
                        destination: fragment.offsetBy(dx: -bounds.minX, dy: -bounds.minY), data: tile.data)
                }
            default: return []
            }
        }
    }

    private func empty(width: Int = 0, height: Int = 0) -> Self { Self(width: width, height: height, format: pixelFormat, bytesPerPixel: bytesPerPixel, colorSpace: colorSpace, tiles: [:]) }
}

public final class RasterCache: Sendable {
    public struct Configuration: Equatable, Sendable {
        public var frameTTL: UInt64
        public var idleDuration: Duration
        public var maxEntriesPerTier: Int
        public var maxBytesPerTier: Int?
        public var maxEditBakeDimension: Int
        public var pressurePolicy: PressurePolicy

        public static let standard = Self()

        public init(
            frameTTL: UInt64 = 90, idleDuration: Duration = .seconds(3), maxEntriesPerTier: Int = 64, maxBytesPerTier: Int? = nil, maxEditBakeDimension: Int = 2_560,
            pressurePolicy: PressurePolicy = .manual
        ) {
            self.frameTTL = max(frameTTL, 1)
            self.idleDuration = idleDuration
            self.maxEntriesPerTier = max(maxEntriesPerTier, 1)
            self.maxBytesPerTier = maxBytesPerTier
            self.maxEditBakeDimension = max(maxEditBakeDimension, 1)
            self.pressurePolicy = pressurePolicy
        }
    }

    private struct CacheEntry: Sendable {
        let texture: any MTLTexture
        let allocatedSize: Int
        var pinned: Bool
        var lastFrame: UInt64
        var lastElapsed: Duration
    }

    private struct Preparation: Hashable, Sendable {
        let key: RasterCacheKey
        let id: UUID
    }

    private struct Waiter: Sendable {
        let preparation: Preparation
        let pinned: Bool
        let publishes: Bool
    }

    private struct CacheState {
        var currentFrame: UInt64 = 0
        var entries: [CacheTier: BoundedCache<RasterCacheKey, CacheEntry>]
        var waiters: [UUID: Waiter] = [:]

        var count: Int { entries.values.reduce(0) { count, tier in count + tier.count } }

        mutating func removeEntries(where predicate: (RasterCacheKey, CacheEntry) -> Bool) { CacheTier.allCases.forEach { entries[$0]?.removeAll(where: predicate) } }

        mutating func touch(_ key: RasterCacheKey, at now: Duration, pinning: Bool = false) -> (any MTLTexture)? {
            entries[key.tier]?.peek(key).map { existing in
                var entry = existing
                (entry.lastFrame, entry.lastElapsed, entry.pinned) = (currentFrame, now, entry.pinned || pinning)
                entries[key.tier]?[key] = entry
                return entry.texture
            }
        }

        mutating func insert(_ texture: any MTLTexture, for key: RasterCacheKey, pinned: Bool, at now: Duration) {
            let root = storage(of: texture) as? any MTLResource
            let surface = (root as? any MTLTexture)?.iosurface
            let cost = max(texture.allocatedSize, root?.allocatedSize ?? 0, root?.heap?.allocatedSize ?? 0, surface.map(IOSurfaceGetAllocSize) ?? 0)
            entries[key.tier]?[key] = CacheEntry(texture: texture, allocatedSize: cost, pinned: pinned, lastFrame: currentFrame, lastElapsed: now)
        }
    }

    private let frameTTL: UInt64
    private let idleDuration: Duration
    private let editBakeDimensionLimit: Int
    private let elapsed: @Sendable () -> Duration
    private let state: Mutex<CacheState>
    private let preparations = SharedTasks<Preparation, any MTLTexture, RenderingError>()
    private let pressure = PressureSubscription()

    public init<C: Clock<Duration>>(configuration: Configuration = .standard, clock: C = ContinuousClock()) {
        let start = clock.now
        self.frameTTL = configuration.frameTTL
        self.idleDuration = configuration.idleDuration
        self.editBakeDimensionLimit = configuration.maxEditBakeDimension
        self.elapsed = { start.duration(to: clock.now) }
        let tier = BoundedCache<RasterCacheKey, CacheEntry>(capacity: configuration.maxEntriesPerTier, costLimit: configuration.maxBytesPerTier) { _, entry in (entry.allocatedSize, entry.pinned) }
        self.state = Mutex(CacheState(entries: Dictionary(uniqueKeysWithValues: CacheTier.allCases.map { ($0, tier) })))
        switch configuration.pressurePolicy {
        case .manual: ()
        case .automatic: observeSystemPressure()
        }
    }

    public var count: Int { state.withLock { held in held.count } }

    // --- [LOOKUPS]

    public func count(in tier: CacheTier) -> Int { state.withLock { held in held.entries[tier]?.count ?? 0 } }

    public func texture(for key: RasterCacheKey) -> (any MTLTexture)? {
        let now = elapsed()
        return state.withLock { held in held.touch(key, at: now) }
    }

    // --- [POPULATION]

    public func prepare(_ key: RasterCacheKey, pinned: Bool = false, commit: @escaping @Sendable () async throws(RenderingError) -> any MTLTexture) async throws(RenderingError) -> any MTLTexture {
        try RenderingError.checkCancellation()
        let (now, waiter) = (elapsed(), UUID())
        let (cached, preparation) = state.withLock { held in
            let cached = held.touch(key, at: now, pinning: pinned)
            let preparation = held.waiters.values.lazy.map(\.preparation).first { $0.key == key } ?? Preparation(key: key, id: waiter)
            held.waiters[waiter] = cached == nil ? Waiter(preparation: preparation, pinned: pinned, publishes: true) : nil
            return (cached, preparation)
        }
        defer { state.withLock { held in held.waiters[waiter] = nil } }
        @Sendable func render() async throws(RenderingError) -> any MTLTexture {
            let texture = try await commit()
            try Self.validate(texture, for: key)
            return publish(texture, from: preparation)
        }
        return switch cached {
        case let cached?: cached
        case nil: try await preparations.value(for: preparation, render)
        }
    }

    private func publish(_ texture: any MTLTexture, from preparation: Preparation) -> any MTLTexture {
        let now = elapsed()
        return state.withLock { held in
            let publishing = held.waiters.values.filter { waiter in waiter.publishes && waiter.preparation == preparation }
            let pinned = publishing.contains(where: \.pinned)
            switch publishing.isEmpty ? texture : held.touch(preparation.key, at: now, pinning: pinned) {
            case let existing?: return existing
            case nil:
                held.insert(texture, for: preparation.key, pinned: pinned, at: now)
                return texture
            }
        }
    }

    public func buildLanczosPyramid(from revision: RasterRevision, levels: Int, using queue: ImagingQueue) async throws(RenderingError) -> [any MTLTexture] {
        try RenderingError.require(levels > 0, .parameters)
        let (bounds, baseWidth, baseHeight) = try revision.bounds.finitePixelExtent()
        let source = revision.image().transformed(by: CGAffineTransform(translationX: -bounds.minX, y: -bounds.minY))
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: queue.colorContract.pixelFormat(for: .working), width: baseWidth, height: baseHeight, mipmapped: true)
        var textures: [any MTLTexture] = []
        try await (0..<min(levels, descriptor.mipmapLevelCount)).async.forEach { level async throws(RenderingError) in
            let key = RasterCacheKey(tier: .lanczosPyramid, revision: revision.id, on: queue.device, color: queue.colorContract, level: level)
            let larger = textures.last
            let texture = try await prepare(key) { () async throws(RenderingError) in
                let width = max(1, baseWidth >> level)
                let height = max(1, baseHeight >> level)
                let scaled: CIImage
                switch larger {
                case nil: scaled = source
                case let larger?:
                    let space = try queue.colorContract.colorSpace(for: .working)
                    let filter = CIFilter.lanczosScaleTransform()
                    filter.inputImage = try ImageTexture(larger, colorSpace: space, orientation: .downMirrored, alpha: .premultiplied).image().clampedToExtent()
                    filter.scale = Float(height) / Float(larger.height)
                    filter.aspectRatio = Float(width) / Float(larger.width) / filter.scale
                    switch filter.outputImage {
                    case let output?: scaled = output
                    case nil: throw .renderFailed(nil)
                    }
                }
                let target = try queue.makeTexture(width: width, height: height, role: .working)
                try await queue.render(scaled, to: target, bounds: CGRect(x: 0, y: 0, width: width, height: height))
                return target
            }
            textures.append(texture)
        }
        try RenderingError.checkCancellation()
        return textures
    }

    public func bakeEdit(_ revision: RasterRevision, using queue: ImagingQueue) async throws(RenderingError) -> any MTLTexture {
        let key = RasterCacheKey(tier: .editBake, revision: revision, on: queue.device, color: queue.colorContract)
        return try await prepare(key) { () async throws(RenderingError) in
            let (image, width, height) = try revision.image().fitted(longestSide: self.editBakeDimensionLimit)
            let texture = try queue.makeTexture(width: width, height: height, role: .intermediate)
            try await queue.render(image, to: texture, role: .intermediate)
            return texture
        }
    }

    public func store(_ texture: any MTLTexture, for key: RasterCacheKey, pinned: Bool = false) throws(RenderingError) {
        try Self.validate(texture, for: key)
        let now = elapsed()
        state.withLock { held in held.insert(texture, for: key, pinned: pinned, at: now) }
    }

    private static func validate(_ texture: any MTLTexture, for key: RasterCacheKey) throws(RenderingError) { try RenderingError.require(ObjectIdentifier(texture.device) == key.device, .sameDevice) }

    // --- [EVICTION]

    @discardableResult public func advanceFrame() -> Int {
        let now = elapsed()
        return state.withLock { held in
            held.currentFrame &+= 1
            return evictExpired(in: &held, now: now)
        }
    }

    @discardableResult public func sweepExpired() -> Int {
        let now = elapsed()
        return state.withLock { held in evictExpired(in: &held, now: now) }
    }

    private func evictExpired(in held: inout CacheState, now: Duration) -> Int {
        let currentFrame = held.currentFrame
        let before = held.count
        held.removeEntries { _, entry in !entry.pinned && (currentFrame &- entry.lastFrame >= frameTTL || now - entry.lastElapsed >= idleDuration) }
        return before - held.count
    }

    public func invalidate(_ revision: RasterRevision, tier: CacheTier? = nil) {
        state.withLock { held in
            let matches: (RasterCacheKey) -> Bool = { key in key.revision == revision.id && (tier == nil || key.tier == tier) }
            held.removeEntries { key, _ in matches(key) }
            held.waiters = held.waiters.filter { _, waiter in !matches(waiter.preparation.key) }
        }
    }

    // --- [MEMORY_PRESSURE]

    public func observeSystemPressure() { observePressure(MemoryPressure.levels().filter { level in level > .normal }) }

    @discardableResult public func observePressure<S: AsyncSequence<MemoryPressure, Never> & Sendable>(_ levels: S) -> Task<Void, Never> {
        pressure.observe(levels) { [weak self] level in self?.applyMemoryPressure(level) }
    }

    @discardableResult public func applyMemoryPressure(_ level: MemoryPressure) -> Int {
        state.withLock { held in
            let initialCount = held.count
            held.removeEntries { key, entry in !Self.shouldRetain(tier: key.tier, pinned: entry.pinned, under: level) }
            held.waiters = held.waiters.mapValues { waiter in
                Waiter(preparation: waiter.preparation, pinned: waiter.pinned, publishes: waiter.publishes && Self.shouldRetain(tier: waiter.preparation.key.tier, pinned: waiter.pinned, under: level))
            }
            return initialCount - held.count
        }
    }

    private static func shouldRetain(tier: CacheTier, pinned: Bool, under level: MemoryPressure) -> Bool {
        switch level {
        case .critical: pinned
        case .normal: true
        case .warning: pinned || (tier != .viewportLayer && tier != .postCrop)
        }
    }

    public func stopObservingPressure() { pressure.stop() }
}
