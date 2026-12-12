internal import Caching
public import CoreGraphics
@unsafe @preconcurrency public import CoreImage
internal import CoreImage.CIFilterBuiltins
public import Encoding
public import Foundation
public import ImageIO
internal import IOSurface
@unsafe @preconcurrency public import Metal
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
    // --- [PROPERTIES]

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

    public init(_ image: CIImage, metadata: CGImageMetadata? = nil, layout: StreamingPixelLayout? = nil) throws(DomainError<ImagingReason>) {
        let (bounds, _, _) = try image.extent.finitePixelExtent(subject: "RasterRevision")
        self.init(id: ID(value: UUID()), bounds: bounds, colorSpace: image.colorSpace, layout: layout ?? (image.contentHeadroom > 1 ? .rgba16Float : .rgba8), metadata: metadata) { region in
            image.cropped(to: region)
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

    // --- [OPERATIONS]

    public static func == (left: Self, right: Self) -> Bool { left.id == right.id }

    public func hash(into hasher: inout Hasher) { hasher.combine(id) }

    public var metadata: CGImageMetadata? { metadataPacket.flatMap { CGImageMetadataCreateFromXMPData($0 as CFData) } }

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

    public enum Patch: Sendable {
        case replace(Data)
        case clear
    }

    // --- [PROPERTIES]

    public let pixelWidth: Int
    public let pixelHeight: Int
    public let pixelFormat: MTLPixelFormat
    public let bytesPerPixel: Int
    public let colorSpace: CGColorSpace?
    private let revisionID = UUID()
    private let tiles: [TileCoordinate: Data]

    public init(pixelWidth: Int, pixelHeight: Int, pixelFormat: MTLPixelFormat = .rgba8Unorm, colorSpace: CGColorSpace? = nil, tiles: [TileCoordinate: Data] = [:]) throws(DomainError<ImagingReason>) {
        switch PixelBlockLayout(format: pixelFormat) {
        case let layout? where pixelWidth >= 0 && pixelHeight >= 0 && layout.width == 1 && layout.height == 1:
            let space = colorSpace ?? CGColorSpace(name: pixelFormat == .rgba16Float || pixelFormat == .rgba32Float ? CGColorSpace.extendedLinearDisplayP3 : CGColorSpace.sRGB)
            self.init(width: pixelWidth, height: pixelHeight, format: pixelFormat, bytesPerPixel: layout.bytes, colorSpace: space, tiles: tiles)
            _ = try tiles.map { coordinate, data throws(DomainError<ImagingReason>) in try validate(data, at: coordinate) }
        default: throw .init(subject: "RasterSnapshot", reason: .invalidInput("Invalid extent or non-linear pixel layout"))
        }
    }

    private init(width: Int, height: Int, format: MTLPixelFormat, bytesPerPixel: Int, colorSpace: CGColorSpace?, tiles: [TileCoordinate: Data]) {
        self.pixelWidth = width
        self.pixelHeight = height
        self.pixelFormat = format
        self.bytesPerPixel = bytesPerPixel
        self.colorSpace = colorSpace
        self.tiles = tiles
    }

    // --- [OPERATIONS]

    public var storedTileCount: Int { tiles.count }

    public var dirtyCoordinates: [TileCoordinate] { Array(tiles.keys) }

    public func tile(at coordinate: TileCoordinate) -> Data? { tiles[coordinate] }

    public static func == (left: Self, right: Self) -> Bool {
        left.revisionID == right.revisionID
            || (left.pixelWidth == right.pixelWidth && left.pixelHeight == right.pixelHeight && left.pixelFormat == right.pixelFormat && left.colorSpace == right.colorSpace
                && left.tiles == right.tiles)
    }

    public func revision(at level: UInt16 = 0) throws(DomainError<ImagingReason>) -> RasterRevision {
        let format: CIFormat =
            switch pixelFormat {
            case .r8Unorm, .r8Unorm_srgb: .R8
            case .r16Unorm: .R16
            case .r16Float: .Rh
            case .r32Float: .Rf
            case .rg8Unorm, .rg8Unorm_srgb: .RG8
            case .rg16Unorm: .RG16
            case .rg16Float: .RGh
            case .rg32Float: .RGf
            case .rgba8Unorm, .rgba8Unorm_srgb: .RGBA8
            case .bgra8Unorm, .bgra8Unorm_srgb: .BGRA8
            case .rgba16Unorm: .RGBA16
            case .rgba16Float: .RGBAh
            case .rgba32Float: .RGBAf
            default: throw .init(subject: "RasterSnapshot", reason: .invalidInput("Pixel format cannot be represented as Core Image color data"))
            }
        let size = extent(at: level)
        let (bounds, _, _) = try CGRect(x: 0, y: 0, width: size.width, height: size.height).finitePixelExtent(subject: "RasterSnapshot")
        let layout: StreamingPixelLayout =
            switch format {
            case .R8, .RG8, .RGBA8, .BGRA8: .rgba8
            default: .rgba16Float
            }
        return RasterRevision(id: .init(value: revisionID, level: level), bounds: bounds, colorSpace: colorSpace, layout: layout) { region in
            let fragments = tiles(in: region, level: level, height: size.height).compactMap { coordinate, data in tileImage(data, at: coordinate, within: region, height: size.height, format: format) }
            let clear = CIImage(color: .clear).cropped(to: region)
            return fragments.isEmpty ? clear : Self.composite(fragments[...]).composited(over: clear)
        }
    }

    private func tiles(in region: CGRect, level: UInt16, height: Int) -> [(TileCoordinate, Data)] {
        let dimension = CGFloat(Self.tileDimension)
        let firstColumn = Int32(exactly: floor(region.minX / dimension))
        let lastColumn = Int32(exactly: ceil(region.maxX / dimension) - 1)
        let firstRow = Int32(exactly: floor((CGFloat(height) - region.maxY) / dimension))
        let lastRow = Int32(exactly: ceil((CGFloat(height) - region.minY) / dimension) - 1)
        return switch (firstColumn, lastColumn, firstRow, lastRow) {
        case let (left?, right?, top?, bottom?) where right >= left && bottom >= top && Double(Int(right) - Int(left) + 1) * Double(Int(bottom) - Int(top) + 1) < Double(tiles.count):
            (top...bottom).flatMap { y in
                (left...right).compactMap { x in
                    let coordinate = TileCoordinate(x: x, y: y, level: level)
                    return tiles[coordinate].map { (coordinate, $0) }
                }
            }
        default: tiles.compactMap { coordinate, data in coordinate.level == level ? (coordinate, data) : nil }
        }
    }

    private func tileImage(_ data: Data, at coordinate: TileCoordinate, within region: CGRect, height: Int, format: CIFormat) -> CIImage? {
        let dimension = Self.tileDimension
        let rowBytes = dimension * bytesPerPixel
        let (rows, trailingBytes) = data.count.quotientAndRemainder(dividingBy: rowBytes)
        let x = Int(coordinate.x) * dimension
        let top = height - Int(coordinate.y) * dimension
        let bounds = CGRect(x: x, y: top - dimension, width: dimension, height: dimension)
        switch bounds.intersection(region) {
        case let overlap where overlap.hasFinitePixels && !data.isEmpty:
            let fragments = [(width: dimension, height: rows, offset: 0), (width: trailingBytes / bytesPerPixel, height: 1, offset: rows * rowBytes)].compactMap { fragment -> CIImage? in
                let row = fragment.offset / rowBytes
                let destination = CGRect(x: x, y: top - row - fragment.height, width: fragment.width, height: fragment.height)
                let stride = fragment.width * bytesPerPixel
                return switch destination.intersection(overlap) {
                case let clipped where clipped.hasFinitePixels:
                    CIImage(bitmapData: data.dropFirst(fragment.offset).prefix(stride * fragment.height), bytesPerRow: stride, size: destination.size, format: format, colorSpace: colorSpace)
                        .transformed(by: CGAffineTransform(translationX: destination.minX, y: destination.minY)).cropped(to: clipped)
                default: nil
                }
            }
            return fragments.isEmpty ? nil : Self.composite(fragments[...])
        default: return nil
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

    public func applying(_ patches: [TileCoordinate: Patch]) throws(DomainError<ImagingReason>) -> Self {
        let replacements = try patches.map { coordinate, patch throws(DomainError<ImagingReason>) -> (TileCoordinate, Data?) in
            switch patch {
            case .replace(let data):
                try validate(data, at: coordinate)
                return (coordinate, data)
            case .clear:
                try validate(nil, at: coordinate)
                return (coordinate, nil)
            }
        }
        let changes = replacements.filter { coordinate, data in tiles[coordinate] != data }
        switch changes.first {
        case nil: return self
        case .some:
            var updated = tiles
            changes.forEach { coordinate, data in updated[coordinate] = data }
            return Self(width: pixelWidth, height: pixelHeight, format: pixelFormat, bytesPerPixel: bytesPerPixel, colorSpace: colorSpace, tiles: updated)
        }
    }

    public func merging(_ newer: Self) throws(DomainError<ImagingReason>) -> Self {
        switch (pixelFormat == newer.pixelFormat, colorSpace == newer.colorSpace) {
        case (true, true):
            Self(
                width: max(pixelWidth, newer.pixelWidth), height: max(pixelHeight, newer.pixelHeight), format: pixelFormat, bytesPerPixel: bytesPerPixel, colorSpace: colorSpace,
                tiles: tiles.merging(newer.tiles) { _, incoming in incoming })
        default: throw .init(subject: "RasterSnapshot", reason: .invalidInput("Snapshots use different pixel formats or color spaces"))
        }
    }

    private func validate(_ data: Data?, at coordinate: TileCoordinate) throws(DomainError<ImagingReason>) {
        let dimensions = extent(at: coordinate.level)
        let x = Int(coordinate.x) * Self.tileDimension
        let y = Int(coordinate.y) * Self.tileDimension
        let count = data?.count ?? 0
        let capacity = Self.tileDimension * Self.tileDimension * bytesPerPixel
        switch count {
        case _ where !(0..<dimensions.width).contains(x) || !(0..<dimensions.height).contains(y): throw .init(subject: "RasterSnapshot", reason: .invalidInput("Tile coordinate is outside its level"))
        case (capacity + 1)...: throw .init(subject: "RasterSnapshot", reason: .invalidInput("tile payload of \(count) bytes exceeds \(capacity) bytes"))
        case _ where !count.isMultiple(of: bytesPerPixel): throw .init(subject: "RasterSnapshot", reason: .invalidInput("Tile payload ends with a partial pixel"))
        default: ()
        }
    }

    private func extent(at level: UInt16) -> (width: Int, height: Int) { (min(pixelWidth, max(1, pixelWidth >> level)), min(pixelHeight, max(1, pixelHeight >> level))) }

    private func empty(width: Int = 0, height: Int = 0) -> Self { Self(width: width, height: height, format: pixelFormat, bytesPerPixel: bytesPerPixel, colorSpace: colorSpace, tiles: [:]) }

    public func cropped(to pixelRect: CGRect) -> Self {
        let image = CGRect(x: 0, y: 0, width: pixelWidth, height: pixelHeight)
        let clipped = pixelRect.hasFinitePixels ? pixelRect.intersection(image).integral : .null
        return switch clipped {
        case image: self
        case let area where area.hasFinitePixels: cropped(overlap: area)
        default: empty()
        }
    }

    private struct Row: Sendable {
        let coordinate: TileCoordinate
        let destination: Int
        let bytes: Data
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
                return (level, (x: x..<(x + dimensions.width), y: y..<(y + dimensions.height)))
            })
        let rowStride = Self.tileDimension * bytesPerPixel
        let segments = tiles.lazy.flatMap { coordinate, data in levelBounds[coordinate.level].map { crop in rows(from: coordinate, bytes: data, crop: crop, rowStride: rowStride) } ?? [] }
        let rebased = Dictionary(grouping: segments, by: \.coordinate).mapValues { rows in
            let length = rows.lazy.map { row in row.destination + row.bytes.count }.max() ?? 0
            var tile = Data(count: length)
            rows.forEach { row in tile.replaceSubrange(row.destination..<(row.destination + row.bytes.count), with: row.bytes) }
            return tile
        }
        return Self(width: output.pixelWidth, height: output.pixelHeight, format: pixelFormat, bytesPerPixel: bytesPerPixel, colorSpace: colorSpace, tiles: rebased)
    }

    private func rows(from coordinate: TileCoordinate, bytes: Data, crop: (x: Range<Int>, y: Range<Int>), rowStride: Int) -> [Row] {
        let dimension = Self.tileDimension
        let x = Int(coordinate.x) * dimension
        let y = Int(coordinate.y) * dimension
        let sourceX = (x..<(x + dimension)).clamped(to: crop.x)
        let sourceY = (y..<(y + dimension)).clamped(to: crop.y)
        let targetX = (sourceX.lowerBound - crop.x.lowerBound)..<(sourceX.upperBound - crop.x.lowerBound)
        return switch targetX {
        case let extent where !extent.isEmpty:
            sourceY.flatMap { sourceRow in
                let targetRow = sourceRow - crop.y.lowerBound
                let targetTiles = (extent.lowerBound / dimension)...((extent.upperBound - 1) / dimension)
                return targetTiles.compactMap { tileX in
                    let tileStart = tileX * dimension
                    let targetSegment = extent.clamped(to: tileStart..<(tileStart + dimension))
                    let sourceColumn = targetSegment.lowerBound + crop.x.lowerBound - x
                    let sourceOffset = (sourceRow - y) * rowStride + sourceColumn * bytesPerPixel
                    let byteCount = min(bytes.count - sourceOffset, targetSegment.count * bytesPerPixel)
                    return switch byteCount {
                    case 1...:
                        Row(
                            coordinate: TileCoordinate(x: Int32(tileX), y: Int32(targetRow / dimension), level: coordinate.level),
                            destination: targetRow.quotientAndRemainder(dividingBy: dimension).remainder * rowStride + (targetSegment.lowerBound - tileStart) * bytesPerPixel,
                            bytes: bytes[(bytes.startIndex + sourceOffset)..<(bytes.startIndex + sourceOffset + byteCount)])
                    default: nil
                    }
                }
            }
        default: []
        }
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
        let allocatedSize: Int
        var pinned: Bool
        var lastFrame: UInt64
        var lastElapsed: Duration
    }

    private struct InFlightPrepare: Sendable {
        let id: UUID
        var pinned: Bool
        var publishes: Bool = true
        let task: Task<Result<any MTLTexture, DomainError<ImagingReason>>, Never>
    }

    private enum Preparation: Sendable {
        case cached(any MTLTexture)
        case pending(Task<Result<any MTLTexture, DomainError<ImagingReason>>, Never>)
    }

    private struct CacheState {
        var currentFrame: UInt64 = 0
        var entries: [CacheTier: BoundedCache<RasterCacheKey, CacheEntry>]
        var inFlightPrepares: [RasterCacheKey: InFlightPrepare] = [:]

        var count: Int { entries.values.reduce(0) { count, tier in count + tier.count } }

        mutating func removeEntries(where predicate: (RasterCacheKey, CacheEntry) -> Bool) { CacheTier.allCases.forEach { entries[$0]?.removeAll(where: predicate) } }

        mutating func discardPublications(where predicate: (RasterCacheKey, InFlightPrepare) -> Bool) {
            inFlightPrepares.keys.filter { key in inFlightPrepares[key].map { predicate(key, $0) } == true }.forEach { key in
                inFlightPrepares[key]?.pinned = false
                inFlightPrepares[key]?.publishes = false
            }
        }

        mutating func touch(_ key: RasterCacheKey, at now: Duration, pinning: Bool = false) -> (any MTLTexture)? {
            entries[key.tier]?[key].map { existing in
                var entry = existing
                entry.lastFrame = currentFrame
                entry.lastElapsed = now
                entry.pinned = entry.pinned || pinning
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

    // --- [STATE]

    private let frameTTL: UInt64
    private let idleDuration: Duration
    private let elapsed: @Sendable () -> Duration
    private let state: Mutex<CacheState>
    private let pressure = PressureSubscription()

    public init<C: Clock<Duration>>(
        frameTTL: UInt64 = defaultFrameTTL, idleDuration: Duration = defaultIdleDuration, maxEntriesPerTier: Int = 64, maxBytesPerTier: Int? = nil, clock: C = ContinuousClock(),
        pressurePolicy: PressurePolicy = .manual
    ) {
        let start = clock.now
        self.frameTTL = max(frameTTL, 1)
        self.idleDuration = idleDuration
        self.elapsed = { start.duration(to: clock.now) }
        let tier = BoundedCache<RasterCacheKey, CacheEntry>(capacity: maxEntriesPerTier, costLimit: maxBytesPerTier) { _, entry in (entry.allocatedSize, entry.pinned) }
        self.state = Mutex(CacheState(entries: Dictionary(uniqueKeysWithValues: CacheTier.allCases.map { ($0, tier) })))
        switch pressurePolicy {
        case .manual: break
        case .automatic: observeSystemPressure()
        }
    }

    // --- [LOOKUPS]

    public var count: Int { state.withLock { held in held.count } }

    public func count(in tier: CacheTier) -> Int { state.withLock { held in held.entries[tier]?.count ?? 0 } }

    public func texture(for key: RasterCacheKey) -> (any MTLTexture)? {
        let now = elapsed()
        return state.withLock { held in held.touch(key, at: now) }
    }

    // --- [POPULATION]

    public func prepare(
        _ key: RasterCacheKey, pinned: Bool = false, commit: @escaping @Sendable () async throws(DomainError<ImagingReason>) -> any MTLTexture
    ) async throws(DomainError<ImagingReason>) -> any MTLTexture {
        try checkImagingCancellation(subject: "RasterCache")
        let now = elapsed()
        let preparation: Preparation = state.withLock { held in
            switch held.touch(key, at: now, pinning: pinned) {
            case let existing?: return .cached(existing)
            case nil:
                switch held.inFlightPrepares[key] {
                case var existing?:
                    existing.pinned = existing.pinned || pinned
                    existing.publishes = true
                    held.inFlightPrepares[key] = existing
                    return .pending(existing.task)
                case nil:
                    let id = UUID()
                    let task = Task {
                        let outcome = await Result { () async throws(DomainError<ImagingReason>) in
                            let texture = try await commit()
                            try Self.validate(texture, for: key)
                            return texture
                        }
                        return finishPrepare(outcome, key: key, id: id)
                    }
                    held.inFlightPrepares[key] = InFlightPrepare(id: id, pinned: pinned, task: task)
                    return .pending(task)
                }
            }
        }
        switch preparation {
        case .cached(let texture): return texture
        case .pending(let task):
            let outcome = await task.value
            try checkImagingCancellation(subject: "RasterCache")
            return try outcome.get()
        }
    }

    private func finishPrepare(_ outcome: Result<any MTLTexture, DomainError<ImagingReason>>, key: RasterCacheKey, id: UUID) -> Result<any MTLTexture, DomainError<ImagingReason>> {
        let now = elapsed()
        let cached: (any MTLTexture)? = state.withLock { held in
            switch held.inFlightPrepares[key] {
            case let pending? where pending.id == id:
                held.inFlightPrepares[key] = nil
                switch outcome {
                case .success(let texture) where pending.publishes:
                    switch held.touch(key, at: now, pinning: pending.pinned) {
                    case let existing?: return existing
                    case nil:
                        held.insert(texture, for: key, pinned: pending.pinned, at: now)
                        return texture
                    }
                default: return nil
                }
            default: return nil
            }
        }
        return cached.map(Result.success) ?? outcome
    }

    public func buildLanczosPyramid(from revision: RasterRevision, levels: Int, using queue: ImagingQueue) async throws(DomainError<ImagingReason>) -> [any MTLTexture] {
        let levelCap: Int =
            switch levels {
            case 1...: min(levels, Int.bitWidth - 1)
            default: throw .init(subject: "LanczosPyramid", reason: .invalidInput("level count \(levels) must be positive"))
            }
        let (_, baseWidth, baseHeight) = try revision.bounds.finitePixelExtent(subject: "LanczosPyramid")
        let source = revision.image()
        let descriptors: [(level: Int, width: Int, height: Int, scale: Double)] = (0..<levelCap).compactMap { level in
            let width = max(1, baseWidth >> level)
            let height = max(1, baseHeight >> level)
            let divisor = Double(1 << level)
            return level == 0 || width > 1 || height > 1 ? (level, width, height, 1 / divisor) : nil
        }
        func build(
            from remaining: ArraySlice<(level: Int, width: Int, height: Int, scale: Double)>, into textures: consuming [any MTLTexture]
        ) async throws(DomainError<ImagingReason>) -> [any MTLTexture] {
            switch remaining.first {
            case nil: return textures
            case let descriptor?:
                let key = RasterCacheKey(tier: .lanczosPyramid, revision: revision.id, on: queue.device, color: queue.colorContract, level: descriptor.level)
                let texture = try await prepare(key) { () async throws(DomainError<ImagingReason>) in
                    let scaled: CIImage
                    switch descriptor.level {
                    case 0: scaled = source
                    default:
                        let lanczos = CIFilter.lanczosScaleTransform()
                        lanczos.inputImage = source
                        lanczos.scale = Float(descriptor.scale)
                        switch lanczos.outputImage {
                        case let output?: scaled = output
                        case nil: throw .init(subject: "LanczosPyramid", reason: .renderFailed(nil))
                        }
                    }
                    let target = try queue.makeTexture(width: descriptor.width, height: descriptor.height, role: .working)
                    let targetBounds = CGRect(x: scaled.extent.minX, y: scaled.extent.minY, width: CGFloat(descriptor.width), height: CGFloat(descriptor.height))
                    _ = try await queue.render(scaled, to: target, bounds: targetBounds, role: .working)
                    return target
                }
                var committed = textures
                committed.append(texture)
                return try await build(from: remaining.dropFirst(), into: committed)
            }
        }
        return try await build(from: descriptors[...], into: [])
    }

    public func bakeEdit(_ revision: RasterRevision, using queue: ImagingQueue) async throws(DomainError<ImagingReason>) -> any MTLTexture {
        let (_, width, height) = try revision.bounds.finitePixelExtent(subject: "EditBake")
        let key = RasterCacheKey(tier: .editBake, revision: revision, on: queue.device, color: queue.colorContract)
        return try await prepare(key) { () async throws(DomainError<ImagingReason>) in
            let image = revision.image()
            let longest = max(width, height)
            let scale: CGFloat = longest > Self.maxEditBakeDimension ? CGFloat(Self.maxEditBakeDimension) / CGFloat(longest) : 1
            let targetWidth = max(1, Int((CGFloat(width) * scale).rounded()))
            let targetHeight = max(1, Int((CGFloat(height) * scale).rounded()))
            let prepared = scale < 1 ? image.transformed(by: CGAffineTransform(scaleX: scale, y: scale), highQualityDownsample: true) : image
            let texture = try queue.makeTexture(width: targetWidth, height: targetHeight, role: .intermediate)
            let bounds = CGRect(x: prepared.extent.minX, y: prepared.extent.minY, width: CGFloat(targetWidth), height: CGFloat(targetHeight))
            _ = try await queue.render(prepared, to: texture, bounds: bounds, role: .intermediate)
            return texture
        }
    }

    public func store(_ texture: any MTLTexture, for key: RasterCacheKey, pinned: Bool = false) throws(DomainError<ImagingReason>) {
        try Self.validate(texture, for: key)
        let now = elapsed()
        state.withLock { held in held.insert(texture, for: key, pinned: pinned, at: now) }
    }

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

    @discardableResult public func applyMemoryPressure(_ level: MemoryPressure) -> Int {
        state.withLock { held in
            let initialCount = held.count
            held.removeEntries { key, entry in !Self.shouldRetain(tier: key.tier, pinned: entry.pinned, under: level) }
            held.discardPublications { key, entry in !Self.shouldRetain(tier: key.tier, pinned: entry.pinned, under: level) }
            return initialCount - held.count
        }
    }

    public func observeSystemPressure() { observePressure(MemoryPressure.systemLevels()) }

    @discardableResult public func observePressure<S: AsyncSequence<MemoryPressure, Never> & Sendable>(_ levels: S) -> Task<Void, Never> {
        pressure.observe(levels) { [weak self] level in self?.applyMemoryPressure(level) }
    }

    public func stopObservingPressure() { pressure.stop() }

    public func invalidate(_ revision: RasterRevision, tier: CacheTier? = nil) {
        state.withLock { held in
            let matches: (RasterCacheKey) -> Bool = { key in key.revision == revision.id && (tier == nil || key.tier == tier) }
            held.removeEntries { key, _ in matches(key) }
            held.inFlightPrepares = held.inFlightPrepares.filter { key, _ in !matches(key) }
        }
    }

    // --- [CACHE_MAINTENANCE]

    private static func validate(_ texture: any MTLTexture, for key: RasterCacheKey) throws(DomainError<ImagingReason>) {
        switch ObjectIdentifier(texture.device) {
        case key.device: ()
        default: throw .init(subject: "RasterCache", reason: .invalidInput("Texture belongs to another Metal device"))
        }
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
        held.removeEntries { _, entry in !entry.pinned && (currentFrame &- entry.lastFrame >= frameTTL || now - entry.lastElapsed >= idleDuration) }
        return before - held.count
    }
}
