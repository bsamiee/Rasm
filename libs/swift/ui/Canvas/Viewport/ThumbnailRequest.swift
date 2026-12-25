internal import AVFoundation
internal import Concurrency
internal import Containers
internal import CoreFoundation
public import CoreGraphics
internal import Desktop
internal import Foundation
internal import Host
public import Rendering
internal import SwiftUI
internal import Synchronization
internal import System

// --- [TYPES] ---------------------------------------------------------------------------

public enum ImageFetchQuality: CGFloat, CaseIterable, Equatable, Hashable, Sendable {
    case preview = 0.5
    case standard = 1.0
    case high = 1.5
    case full = 2.0
}

public struct ImagePixelBucket: Equatable, Hashable, Sendable {
    public static let minimumBucketDimension = 64

    public let maximumPixelDimension: Int
    public let targetPixelSize: CGSize

    public init(maximumPixelDimension: Int, targetPixelSize: CGSize) {
        let clamped = max(1, maximumPixelDimension)
        self.maximumPixelDimension = clamped
        self.targetPixelSize =
            targetPixelSize.width.isFinite && targetPixelSize.height.isFinite && targetPixelSize.width > 0 && targetPixelSize.height > 0 ? targetPixelSize : CGSize(width: clamped, height: clamped)
    }

    public static func resolve(
        endpointSize: CGSize, displayScale: CGFloat, naturalPixelSize: CGSize? = nil, maximumAllowedDimension: Int? = nil, quality: ImageFetchQuality = .standard, stepMultiplier: CGFloat = sqrt(2.0)
    ) -> Self {
        let scale = displayScale.isFinite && displayScale > 0 ? displayScale : 1
        let factor = quality.rawValue
        let step = stepMultiplier.isFinite && stepMultiplier > 1 ? stepMultiplier : sqrt(2.0)
        let natural = naturalPixelSize.flatMap { $0.isFinite && $0.width > 0 && $0.height > 0 ? $0 : nil }
        let base = CGFloat(minimumBucketDimension)
        let target = endpointSize.isFinite && endpointSize.width > 0 && endpointSize.height > 0 ? endpointSize : CGSize(width: base, height: base)
        let fitted = natural.map { AVMakeRect(aspectRatio: $0, insideRect: CGRect(origin: .zero, size: target)).size } ?? target
        let limit = maximumAllowedDimension.flatMap { $0 > 0 ? $0 : nil } ?? Int.max
        let cap = min(limit, natural.flatMap { Int(exactly: max($0.width, $0.height).rounded(.up)) } ?? limit)
        let desired = min(CGFloat(cap), max(base, max(fitted.width, fitted.height) * scale * factor))
        let bucket = base * pow(step, max(0, ceil(log(desired / base) / log(step))))
        let dimension = Int(exactly: min(CGFloat(cap), bucket.rounded(.up))) ?? cap
        let aspect = natural.map { $0.width / $0.height } ?? fitted.width / fitted.height
        let pixelSize: CGSize =
            aspect >= 1
            ? CGSize(width: CGFloat(dimension), height: max(1, (CGFloat(dimension) / aspect).rounded())) : CGSize(width: max(1, (CGFloat(dimension) * aspect).rounded()), height: CGFloat(dimension))
        return Self(maximumPixelDimension: dimension, targetPixelSize: pixelSize)
    }
}

private struct FileRevisionKey: Equatable, Hashable, Sendable {
    let device: Int64
    let inode: UInt64
    let size: Int64
    let modifiedSeconds: Int
    let modifiedNanoseconds: Int
    let changedSeconds: Int
    let changedNanoseconds: Int

    init(_ stat: Stat) {
        device = Int64(stat.deviceID.rawValue)
        inode = UInt64(stat.inode.rawValue)
        size = stat.size
        modifiedSeconds = stat.st_mtim.tv_sec
        modifiedNanoseconds = stat.st_mtim.tv_nsec
        changedSeconds = stat.st_ctim.tv_sec
        changedNanoseconds = stat.st_ctim.tv_nsec
    }
}

public struct ImageSourceFamily: Hashable, Sendable {
    fileprivate enum Source: Hashable, Sendable {
        case file(URL, FileRevisionKey?)
        case data(Data)
        case raster(RasterRevision)
    }

    fileprivate let source: Source
    fileprivate let region: CGRect?
    fileprivate let index: Int?
    fileprivate let colorSpace: CGColorSpace?
    fileprivate let range: DynamicRangeMode?

    fileprivate init(source: Source, region: CGRect?, index: Int?, colorSpace: CGColorSpace?, range: DynamicRangeMode?) {
        self.source = source
        let bounds = region?.standardized
        self.region = bounds.flatMap { $0.isFiniteNonEmpty ? $0 : nil }
        self.index = index
        self.colorSpace = colorSpace
        self.range = range
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.source == rhs.source && lhs.region == rhs.region && lhs.index == rhs.index && lhs.range == rhs.range && lhs.colorSpace == rhs.colorSpace
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(source)
        hasher.combine(region)
        hasher.combine(index)
        hasher.combine(range)
        hasher.combine(colorSpace.map { CFHash($0) })
    }
}

public struct ThumbnailRequest: Hashable, Sendable {
    public let maximumPixelDimension: Int
    public let sourceFamily: ImageSourceFamily

    public init(thumbnail: ImageThumbnail, maximumPixelDimension: Int, crop: CGRect? = nil, at index: Int? = nil, colorSpace: CGColorSpace? = nil, range: DynamicRangeMode? = nil) {
        let source: ImageSourceFamily.Source =
            switch thumbnail {
            case .file(let url): .file(url, thumbnail.fileVersion.map(FileRevisionKey.init))
            case .data(let data): .data(data)
            }
        self.maximumPixelDimension = max(1, maximumPixelDimension)
        sourceFamily = ImageSourceFamily(source: source, region: crop, index: index, colorSpace: colorSpace, range: range)
    }

    public init(thumbnail: ImageThumbnail, bucket: ImagePixelBucket, crop: CGRect? = nil, at index: Int? = nil, colorSpace: CGColorSpace? = nil, range: DynamicRangeMode? = nil) {
        self.init(thumbnail: thumbnail, maximumPixelDimension: bucket.maximumPixelDimension, crop: crop, at: index, colorSpace: colorSpace, range: range)
    }

    public init(raster: RasterRevision, maximumPixelDimension: Int, region: CGRect? = nil, colorSpace: CGColorSpace? = nil, range: DynamicRangeMode? = nil) {
        self.maximumPixelDimension = max(1, maximumPixelDimension)
        sourceFamily = ImageSourceFamily(source: .raster(raster), region: region, index: nil, colorSpace: colorSpace, range: range)
    }

    public init(raster: RasterRevision, bucket: ImagePixelBucket, region: CGRect? = nil, colorSpace: CGColorSpace? = nil, range: DynamicRangeMode? = nil) {
        self.init(raster: raster, maximumPixelDimension: bucket.maximumPixelDimension, region: region, colorSpace: colorSpace, range: range)
    }

    func image(scale: CGFloat) async throws(RenderingError) -> Image { try await DecodedImageCoalescer.shared.load(for: self).image(scale: scale) }

    func heldImage(scale: CGFloat) -> Image? { DecodedImageCoalescer.decoded.withLock { cache in cache[self] }?.image(scale: scale) }
}

private struct DecodedImagePayload: Sendable {
    let cgImage: CGImage
    let dynamicRange: Image.DynamicRange?

    func image(scale: CGFloat) -> Image { Image(decorative: cgImage, scale: scale).allowedDynamicRange(dynamicRange) }
}

private actor DecodedImageCoalescer {
    private struct InFlight {
        let task: Task<Void, Never>
        var subscribers: [UUID: AsyncStream<Result<DecodedImagePayload, RenderingError>>.Continuation] = [:]
    }

    static let decoded = Mutex(
        BoundedCache<ThumbnailRequest, DecodedImagePayload>(capacity: 256, costLimit: 256 << 20) { _, payload in (cost: payload.cgImage.bytesPerRow * payload.cgImage.height, pinned: false) })
    static let shared: DecodedImageCoalescer = {
        Task { await MemoryPressure.levels().filter { level in level >= .warning }.forEach { _ in decoded.withLock { cache in cache.removeAll() } } }
        return DecodedImageCoalescer()
    }()

    private var inFlight: [ThumbnailRequest: InFlight] = [:]

    func load(for request: ThumbnailRequest) async throws(RenderingError) -> DecodedImagePayload {
        try RenderingError.checkCancellation()
        let key = request
        switch Self.decoded.withLock({ cache in cache[key] }) {
        case let cached?: return cached
        case nil:
            let id = UUID()
            let (results, subscriber) = AsyncStream.makeStream(of: Result<DecodedImagePayload, RenderingError>.self)
            inFlight[
                key,
                default: InFlight(
                    task: Task {
                        let result = await Result { () async throws(RenderingError) in try await Self.decode(request) }
                        switch Task.isCancelled ? nil : inFlight.removeValue(forKey: key) {
                        case let flight?:
                            switch result {
                            case .success(let payload): Self.decoded.withLock { cache in _ = cache.insert(payload, forKey: key) }
                            case .failure: break
                            }
                            flight.subscribers.values.forEach { continuation in
                                continuation.yield(result)
                                continuation.finish()
                            }
                        case nil: break
                        }
                    })
            ].subscribers[id] = subscriber
            let outcome = await results.first { _ in true }
            inFlight[key]?.subscribers[id] = nil
            let abandoned = inFlight[key]?.subscribers.isEmpty == true ? inFlight.removeValue(forKey: key) : nil
            abandoned?.task.cancel()
            try RenderingError.checkCancellation()
            return try (outcome ?? .failure(RenderingError.cancelled)).get()
        }
    }

    @concurrent private static func decode(_ request: ThumbnailRequest) async throws(RenderingError) -> DecodedImagePayload {
        let family = request.sourceFamily
        let dimension = request.maximumPixelDimension
        func preview(_ revision: RasterRevision) async throws(RenderingError) -> CGImage {
            let layout: StreamingPixelLayout? = family.range.map { $0.isExtended ? .rgba16Float : .rgba8 }
            return try await revision.preview(maximumPixelDimension: dimension, in: family.region, layout: layout, colorSpace: family.colorSpace)
        }
        func decode(_ thumbnail: ImageThumbnail) async throws(RenderingError) -> CGImage {
            switch (family.region, family.colorSpace) {
            case (nil, nil): try await thumbnail.decode(maximumPixelDimension: dimension, at: family.index, range: family.range)
            default: try await preview(thumbnail.revision(at: family.index, range: family.range))
            }
        }
        try RenderingError.checkCancellation()
        let pixels: CGImage
        switch family.source {
        case .file(let url, let version):
            let thumbnail = ImageThumbnail.file(url)
            switch thumbnail.fileVersion.map(FileRevisionKey.init) {
            case version:
                let decoded = try await decode(thumbnail)
                switch thumbnail.fileVersion.map(FileRevisionKey.init) {
                case version: pixels = decoded
                default: throw .cancelled
                }
            default: throw .cancelled
            }
        case .data(let bytes): pixels = try await decode(.data(bytes))
        case .raster(let revision): pixels = try await preview(revision)
        }
        try RenderingError.checkCancellation()
        let range: Image.DynamicRange? = family.range.map { $0.isExtended ? .high : .standard } ?? (pixels.contentHeadroom > 1 ? .high : nil)
        return DecodedImagePayload(cgImage: pixels, dynamicRange: range)
    }
}
