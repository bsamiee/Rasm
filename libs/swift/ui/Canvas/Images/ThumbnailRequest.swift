internal import AVFoundation
internal import Concurrency
public import CoreGraphics
internal import Desktop
internal import Encoding
package import Foundation
public import Imaging
internal import Rendering
internal import SwiftUI
internal import System

// --- [TYPES] ---------------------------------------------------------------------------

public struct ThumbnailRequest: Hashable, Sendable {
    private static let pictures = RasterCache<Self, CGImage>()

    public let maximumPixelDimension: Int
    public let allowsEmbedded: Bool
    public var region: CGRect? { sourceFamily.region }
    package let sourceFamily: ImageSourceFamily

    public init(
        _ source: ImageSource, maximumPixelDimension: Int, region: CGRect? = nil, at index: Int? = nil, colorSpace: CGColorSpace? = nil, range: DynamicRangeMode? = nil, allowsEmbedded: Bool = false
    ) {
        self.init(
            sourceFamily: ImageSourceFamily(source: .init(source), region: region, index: index, colorSpace: colorSpace, range: range), maximumPixelDimension: maximumPixelDimension,
            allowsEmbedded: allowsEmbedded)
    }

    public init(raster: RasterRevision, maximumPixelDimension: Int, region: CGRect? = nil, colorSpace: CGColorSpace? = nil, range: DynamicRangeMode? = nil) {
        self.init(sourceFamily: ImageSourceFamily(source: .raster(raster), region: region, colorSpace: colorSpace, range: range), maximumPixelDimension: maximumPixelDimension)
    }

    package init(sourceFamily: ImageSourceFamily, maximumPixelDimension: Int, allowsEmbedded: Bool = false) {
        self.sourceFamily = sourceFamily
        self.maximumPixelDimension = max(1, maximumPixelDimension)
        self.allowsEmbedded = allowsEmbedded
    }

    var heldPicture: DecodedPicture? { sourceFamily.isImmutable ? Self.pictures[self].map { DecodedPicture(request: self, pixels: $0) } : nil }

    func resized(to dimension: Int) -> Self {
        let available: Int
        switch sourceFamily.source {
        case .raster(let revision):
            let size = region?.size ?? revision.bounds.size
            available = Int(exactly: max(size.width, size.height).rounded(.up)) ?? dimension
        case .image, .unknown: available = dimension
        }
        return Self(sourceFamily: sourceFamily, maximumPixelDimension: min(available, dimension), allowsEmbedded: allowsEmbedded)
    }

    @concurrent func picture() async throws(RenderingError) -> DecodedPicture {
        try RenderingError.checkCancellation()
        let family = sourceFamily
        @Sendable func decode() async throws(RenderingError) -> CGImage {
            switch family.source {
            case .image(let source, _), .unknown(let source, _):
                let pixels = try await source.decode(
                    longestSide: maximumPixelDimension, at: family.index, in: region, colorSpace: family.colorSpace, range: family.range, allowsEmbedded: allowsEmbedded)
                try RenderingError.require(family.source.matches, .cancelled)
                return pixels
            case .raster(let revision): return try await revision.preview(longestSide: maximumPixelDimension, in: region, layout: revision.layout.covering(family.range), colorSpace: family.colorSpace)
            }
        }
        try RenderingError.require(family.source.matches, .cancelled)
        let result = await Result { () async throws(RenderingError) in try await family.isReusable ? Self.pictures.prepare(self, keeping: .untilWarning, decode) : decode() }
        try RenderingError.checkCancellation()
        try RenderingError.require(family.source.matches, .cancelled)
        return DecodedPicture(request: self, pixels: try result.get())
    }
}

package struct ImagePixelBucket: Equatable, Hashable, Sendable {
    package let maximumPixelDimension: Int
    package let targetPixelSize: CGSize

    package static func resolve(
        endpointSize: CGSize, displayScale: CGFloat, naturalPixelSize: CGSize? = nil, maximumAllowedDimension: Int? = nil, quality: CGFloat = 1, minimumPixelDimension: Int = 64,
        octaveStep: CGFloat = 0.5
    ) -> Self {
        let scale = displayScale.isFinite && displayScale > 0 ? displayScale : 1
        let octaves = octaveStep.isFinite && octaveStep > 0 ? octaveStep : 0.5
        let natural = naturalPixelSize.flatMap { $0.isPositiveFinite ? $0 : nil }
        let base = CGFloat(max(1, minimumPixelDimension))
        let target = endpointSize.isPositiveFinite ? endpointSize : CGSize(width: base, height: base)
        let fitted = natural.map { AVMakeRect(aspectRatio: $0, insideRect: CGRect(origin: .zero, size: target)).size } ?? target
        let limit = maximumAllowedDimension.flatMap { $0 > 0 ? $0 : nil } ?? Int.max
        let cap = min(limit, natural.flatMap { Int(exactly: max($0.width, $0.height).rounded(.up)) } ?? limit)
        let desired = min(CGFloat(cap), max(base, max(fitted.width, fitted.height) * scale * (quality.isFinite && quality > 0 ? quality : 1)))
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
        case image(ImageSource, Stat?)
        case unknown(ImageSource, UUID)
        case raster(RasterRevision)

        init(_ image: ImageSource) {
            switch image {
            case .data: self = .image(image, nil)
            case .file, .movie: self = image.fileVersion.map { .image(image, $0) } ?? .unknown(image, UUID())
            }
        }

        var matches: Bool {
            switch self {
            case .image(let source, let version?): source.fileVersion == version
            case .image(_, nil), .raster, .unknown: true
            }
        }
    }

    fileprivate let source: Source
    fileprivate let region: CGRect?
    fileprivate let index: Int?
    fileprivate let colorSpace: CGColorSpace?
    fileprivate let range: DynamicRangeMode?

    fileprivate init(source: Source, region: CGRect? = nil, index: Int? = nil, colorSpace: CGColorSpace? = nil, range: DynamicRangeMode? = nil) {
        self.source = source
        self.region = region.map { region in region.size.isPositiveFinite && region.isFiniteNonEmpty ? region : .zero }
        self.index = index
        self.colorSpace = colorSpace
        self.range = range
    }

    @concurrent package static func sampled(_ url: URL) async -> Self { Self(source: .init(.file(url))) }

    package var isReusable: Bool {
        switch source {
        case .unknown: false
        case .image, .raster: true
        }
    }
    package var isCurrent: Bool { isReusable && source.matches }

    var isImmutable: Bool {
        switch source {
        case .image(_, nil), .raster: true
        case .image, .unknown: false
        }
    }
}

struct DecodedPicture: Sendable {
    let request: ThumbnailRequest
    let pixels: CGImage

    func image(scale: CGFloat) -> Image {
        let range: Image.DynamicRange? = request.sourceFamily.range.map { $0.isExtended ? .high : .standard } ?? (pixels.contentHeadroom > 1 ? .high : nil)
        return Image(decorative: pixels, scale: scale).allowedDynamicRange(range)
    }
}
