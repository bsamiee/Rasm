internal import AVFoundation
internal import Concurrency
internal import CoreFoundation
public import CoreGraphics
internal import Desktop
public import Imaging
internal import Rendering
internal import SwiftUI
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
        self.targetPixelSize = targetPixelSize.isPositiveFinite ? targetPixelSize : CGSize(width: clamped, height: clamped)
    }

    public static func resolve(
        endpointSize: CGSize, displayScale: CGFloat, naturalPixelSize: CGSize? = nil, maximumAllowedDimension: Int? = nil, quality: ImageFetchQuality = .standard, stepMultiplier: CGFloat = sqrt(2.0)
    ) -> Self {
        let scale = displayScale.isFinite && displayScale > 0 ? displayScale : 1
        let factor = quality.rawValue
        let step = stepMultiplier.isFinite && stepMultiplier > 1 ? stepMultiplier : sqrt(2.0)
        let natural = naturalPixelSize.flatMap { $0.isPositiveFinite ? $0 : nil }
        let base = CGFloat(minimumBucketDimension)
        let target = endpointSize.isPositiveFinite ? endpointSize : CGSize(width: base, height: base)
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
        case image(ImageSource, FileRevisionKey?)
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
    public let allowsEmbedded: Bool
    public let sourceFamily: ImageSourceFamily

    public init(
        _ source: ImageSource, maximumPixelDimension: Int, region: CGRect? = nil, at index: Int? = nil, colorSpace: CGColorSpace? = nil, range: DynamicRangeMode? = nil, allowsEmbedded: Bool = false
    ) {
        self.maximumPixelDimension = max(1, maximumPixelDimension)
        self.allowsEmbedded = allowsEmbedded
        sourceFamily = ImageSourceFamily(source: .image(source, source.fileVersion.map(FileRevisionKey.init)), region: region, index: index, colorSpace: colorSpace, range: range)
    }

    public init(raster: RasterRevision, maximumPixelDimension: Int, region: CGRect? = nil, colorSpace: CGColorSpace? = nil, range: DynamicRangeMode? = nil) {
        self.maximumPixelDimension = max(1, maximumPixelDimension)
        allowsEmbedded = false
        sourceFamily = ImageSourceFamily(source: .raster(raster), region: region, index: nil, colorSpace: colorSpace, range: range)
    }

    private static let pictures = RasterCache<Self, CGImage>(.init(count: 256, bytes: 256 << 20))

    var heldPicture: DecodedPicture? { Self.pictures[self].map(shown) }

    func picture() async throws(RenderingError) -> DecodedPicture { shown(try await Self.pictures.prepare(self, keeping: .untilWarning) { () async throws(RenderingError) in try await decoded() }) }

    private func shown(_ pixels: CGImage) -> DecodedPicture {
        DecodedPicture(pixels: pixels, dynamicRange: sourceFamily.range.map { range in range.isExtended ? .high : .standard } ?? (pixels.contentHeadroom > 1 ? .high : nil))
    }

    @concurrent private func decoded() async throws(RenderingError) -> CGImage {
        let family = sourceFamily
        let pixels: CGImage
        switch family.source {
        case .image(let source, let version):
            let decoded = try await source.decode(
                longestSide: maximumPixelDimension, at: family.index, in: family.region, colorSpace: family.colorSpace, range: family.range, allowsEmbedded: allowsEmbedded)
            switch source.fileVersion.map(FileRevisionKey.init) {
            case version: pixels = decoded
            default: throw .cancelled
            }
        case .raster(let revision):
            pixels = try await revision.preview(longestSide: maximumPixelDimension, in: family.region, layout: revision.layout.covering(family.range), colorSpace: family.colorSpace)
        }
        try RenderingError.checkCancellation()
        return pixels
    }
}

struct DecodedPicture: Sendable {
    let pixels: CGImage
    fileprivate let dynamicRange: Image.DynamicRange?

    func image(scale: CGFloat) -> Image { Image(decorative: pixels, scale: scale).allowedDynamicRange(dynamicRange) }
}
