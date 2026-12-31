internal import AVFoundation
internal import Concurrency
internal import CoreFoundation
public import CoreGraphics
internal import Desktop
internal import Encoding
internal import Files
internal import Foundation
public import Imaging
internal import Rendering
internal import SwiftUI
internal import System

// --- [TYPES] ---------------------------------------------------------------------------

package enum ImageFetchQuality: CGFloat, CaseIterable, Equatable, Hashable, Sendable {
    case preview = 0.5
    case standard = 1.0
    case high = 1.5
    case full = 2.0
}

package struct ImagePixelBucket: Equatable, Hashable, Sendable {
    package static let minimumBucketDimension = 64

    package let maximumPixelDimension: Int
    package let targetPixelSize: CGSize

    package init(maximumPixelDimension: Int, targetPixelSize: CGSize) {
        let clamped = max(1, maximumPixelDimension)
        self.maximumPixelDimension = clamped
        self.targetPixelSize = targetPixelSize.isPositiveFinite ? targetPixelSize : CGSize(width: clamped, height: clamped)
    }

    package static func resolve(
        endpointSize: CGSize, displayScale: CGFloat, naturalPixelSize: CGSize? = nil, maximumAllowedDimension: Int? = nil, quality: ImageFetchQuality = .standard, stepMultiplier: CGFloat = sqrt(2.0)
    ) -> Self {
        let scale = displayScale.isFinite && displayScale > 0 ? displayScale : 1
        let octaves = stepMultiplier.isFinite && stepMultiplier > 1 && stepMultiplier != sqrt(2.0) ? log2(stepMultiplier) : 0.5
        let natural = naturalPixelSize.flatMap { $0.isPositiveFinite ? $0 : nil }
        let base = CGFloat(minimumBucketDimension)
        let target = endpointSize.isPositiveFinite ? endpointSize : CGSize(width: base, height: base)
        let fitted = natural.map { AVMakeRect(aspectRatio: $0, insideRect: CGRect(origin: .zero, size: target)).size } ?? target
        let limit = maximumAllowedDimension.flatMap { $0 > 0 ? $0 : nil } ?? Int.max
        let cap = min(limit, natural.flatMap { Int(exactly: max($0.width, $0.height).rounded(.up)) } ?? limit)
        let desired = min(CGFloat(cap), max(base, max(fitted.width, fitted.height) * scale * quality.rawValue))
        let nearest = max(0, (log2(desired / base) / octaves).rounded())
        let (lower, upper) = (base * exp2(nearest * octaves), base * exp2((nearest + 1) * octaves))
        let dimension = Int(exactly: min(CGFloat(cap), (lower >= desired ? lower : upper).rounded(.up))) ?? cap
        let aspect = natural.map { $0.width / $0.height } ?? fitted.width / fitted.height
        let shorter = max(1, (CGFloat(dimension) * min(aspect, 1 / aspect)).rounded())
        let pixelSize = aspect >= 1 ? CGSize(width: CGFloat(dimension), height: shorter) : CGSize(width: shorter, height: CGFloat(dimension))
        return Self(maximumPixelDimension: dimension, targetPixelSize: pixelSize)
    }
}

package struct ImageSourceFamily: Hashable, Sendable {
    fileprivate enum Source: Hashable, Sendable {
        case image(ImageSource)
        case raster(RasterRevision)

        var urls: [URL] {
            switch self {
            case .image(.file(let url)), .image(.movie(let url, _)): [url]
            case .image(.data), .raster: []
            }
        }

        var version: Stat? {
            switch self {
            case .image(let source): urls.withSecurityScope { source.fileVersion }
            case .raster: nil
            }
        }
    }

    fileprivate let source: Source
    fileprivate let region: CGRect?
    fileprivate let index: Int?
    fileprivate let colorSpace: CGColorSpace?
    fileprivate let range: DynamicRangeMode?
    private let version: Stat?
    private let selection: UUID?

    fileprivate init(source: Source, region: CGRect?, index: Int?, colorSpace: CGColorSpace?, range: DynamicRangeMode?) {
        self.source = source
        self.region = region.map { region in region.size.isPositiveFinite && region.isFiniteNonEmpty ? region : .zero }
        self.index = index
        self.colorSpace = colorSpace
        self.range = range
        version = source.version
        selection = source.urls.isEmpty || version != nil ? nil : UUID()
    }

    package var isReusable: Bool { selection == nil }

    package var isCurrent: Bool { isReusable && source.version == version }

    fileprivate var isImmutable: Bool { source.urls.isEmpty }

    fileprivate func checkVersion() throws(RenderingError) { try RenderingError.require(!isReusable || isCurrent, .cancelled) }

    package static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.source == rhs.source && lhs.version == rhs.version && lhs.selection == rhs.selection && lhs.region == rhs.region && lhs.index == rhs.index && lhs.range == rhs.range
            && lhs.colorSpace == rhs.colorSpace
    }

    package func hash(into hasher: inout Hasher) {
        hasher.combine(source)
        hasher.combine(version)
        hasher.combine(selection)
        hasher.combine(region)
        hasher.combine(index)
        hasher.combine(range)
        hasher.combine(colorSpace.map { CFHash($0) })
    }
}

public struct ThumbnailRequest: Hashable, Sendable {
    public let maximumPixelDimension: Int
    public let allowsEmbedded: Bool
    package let sourceFamily: ImageSourceFamily

    package init(sourceFamily: ImageSourceFamily, maximumPixelDimension: Int, allowsEmbedded: Bool = false) {
        self.sourceFamily = sourceFamily
        self.maximumPixelDimension = max(1, maximumPixelDimension)
        self.allowsEmbedded = allowsEmbedded
    }

    public init(
        _ source: ImageSource, maximumPixelDimension: Int, region: CGRect? = nil, at index: Int? = nil, colorSpace: CGColorSpace? = nil, range: DynamicRangeMode? = nil, allowsEmbedded: Bool = false
    ) {
        self.init(
            sourceFamily: ImageSourceFamily(source: .image(source), region: region, index: index, colorSpace: colorSpace, range: range), maximumPixelDimension: maximumPixelDimension,
            allowsEmbedded: allowsEmbedded)
    }

    public init(raster: RasterRevision, maximumPixelDimension: Int, region: CGRect? = nil, colorSpace: CGColorSpace? = nil, range: DynamicRangeMode? = nil) {
        self.init(sourceFamily: ImageSourceFamily(source: .raster(raster), region: region, index: nil, colorSpace: colorSpace, range: range), maximumPixelDimension: maximumPixelDimension)
    }

    private static let pictures = RasterCache<Self, CGImage>(.init(count: 256, bytes: 256 << 20))

    var heldPicture: DecodedPicture? { sourceFamily.isImmutable ? Self.pictures[self].map(shown) : nil }

    @concurrent func picture() async throws(RenderingError) -> DecodedPicture {
        try sourceFamily.checkVersion()
        let pixels = try await sourceFamily.isReusable ? Self.pictures.prepare(self, keeping: .untilWarning) { () async throws(RenderingError) in try await decoded() } : decoded()
        try sourceFamily.checkVersion()
        return shown(pixels)
    }

    private func shown(_ pixels: CGImage) -> DecodedPicture {
        DecodedPicture(pixels: pixels, dynamicRange: sourceFamily.range.map { range in range.isExtended ? .high : .standard } ?? (pixels.contentHeadroom > 1 ? .high : nil))
    }

    @concurrent private func decoded() async throws(RenderingError) -> CGImage {
        let family = sourceFamily
        return try await family.source.urls.withSecurityScope { () async throws(RenderingError) in
            try family.checkVersion()
            let pixels =
                switch family.source {
                case .image(let source):
                    try await source.decode(longestSide: maximumPixelDimension, at: family.index, in: family.region, colorSpace: family.colorSpace, range: family.range, allowsEmbedded: allowsEmbedded)
                case .raster(let revision):
                    try await revision.preview(longestSide: maximumPixelDimension, in: family.region, layout: revision.layout.covering(family.range), colorSpace: family.colorSpace)
                }
            try RenderingError.checkCancellation()
            try family.checkVersion()
            return pixels
        }
    }
}

struct DecodedPicture: Sendable {
    let pixels: CGImage
    fileprivate let dynamicRange: Image.DynamicRange?

    func image(scale: CGFloat) -> Image { Image(decorative: pixels, scale: scale).allowedDynamicRange(dynamicRange) }
}
