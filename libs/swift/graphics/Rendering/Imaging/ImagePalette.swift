internal import Algorithms
internal import Color
public import CoreGraphics
@unsafe @preconcurrency public import CoreImage
internal import CoreImage.CIFilterBuiltins
public import Encoding
internal import Foundation
internal import OrderedCollections
internal import simd

// --- [MODELS] --------------------------------------------------------------------------

public struct ImagePalette: Equatable, Sendable {
    // --- [SWATCHES]

    public struct Swatch: Equatable, Sendable {
        public let linearRGB: SIMD3<Float>
        public let weight: Float

        public init(linearRGB: SIMD3<Float>, weight: Float) {
            self.linearRGB = linearRGB
            self.weight = weight
        }

        public var relativeLuminance: Double { PerceptualColor.relativeLuminance(linearSRGB: SIMD3<Double>(linearRGB)) }

        public var prefersLightForeground: Bool { PerceptualColor.prefersLightForeground(linearSRGB: SIMD3<Double>(linearRGB)) }

        public var cgColor: CGColor? {
            ImagingContextCache.linearSRGBSpace.flatMap { space in CGColor(headroom: 0, colorSpace: space, red: CGFloat(linearRGB.x), green: CGFloat(linearRGB.y), blue: CGFloat(linearRGB.z), alpha: 1)
            }
        }

        fileprivate var dominance: (Float, Float, Float, Float) { (weight, linearRGB.x, linearRGB.y, linearRGB.z) }
    }

    // --- [PROPERTIES]

    public let swatches: [Swatch]
    public let dominant: Swatch
    public let accent: Swatch
    public let secondaryAccent: Swatch?

    // --- [EXTRACTION]

    public static func extract(from image: CIImage, count: Int = 5, context: CIContext? = nil) throws(DomainError<ImagingReason>) -> Self? {
        switch image.extent {
        case let bounds where bounds.hasFinitePixels: try ImagePaletteExtractor(context: context)?.palette(in: image, extent: bounds, count: min(max(1, count), 16))
        case let bounds where bounds.isEmpty: nil
        default: throw .init(subject: "ImagePalette", reason: .invalidInput("non-finite image extent"))
        }
    }

    @concurrent public static func extract(from source: ImageThumbnail, count: Int = 5, queue: ImagingQueue? = nil) async throws(DomainError<ImagingReason>) -> Self? {
        let thumbnail = try await source.decode(maximumPixelDimension: ImagePaletteExtractor.maximumDimension)
        try checkImagingCancellation(subject: "ImagePalette")
        return try extract(from: CIImage(cgImage: thumbnail), count: count, context: queue?.ciContext)
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

private struct ImagePaletteExtractor: Sendable {
    // --- [STORAGE]

    static let maximumDimension = 64
    private static let justNoticeableLabDeltaE: Float = 2
    private let space: CGColorSpace
    private let context: CIContext

    init?(context: CIContext?) {
        switch (ImagingContextCache.linearSRGBSpace, context ?? ImagingContextCache.linearSRGBUnpremultiplied) {
        case let (space?, context?): (self.space, self.context) = (space, context)
        default: return nil
        }
    }

    // --- [CLUSTERING]

    func palette(in image: CIImage, extent: CGRect, count: Int) throws(DomainError<ImagingReason>) -> ImagePalette? {
        let maximum = CGFloat(Self.maximumDimension)
        let target = CGSize(width: min(maximum, extent.width.rounded(.up)), height: min(maximum, extent.height.rounded(.up)))
        let scaleX = target.width / extent.width, scaleY = target.height / extent.height
        let transform = CGAffineTransform(translationX: -extent.minX, y: -extent.minY).concatenating(CGAffineTransform(scaleX: scaleX, y: scaleY))
        let prepared = image.transformed(by: transform, highQualityDownsample: true).cropped(to: CGRect(origin: .zero, size: target))
        let clamp = CIFilter.colorClamp()
        clamp.inputImage = prepared
        switch clamp.outputImage {
        case let bounded?:
            let swatches = try prepared.isOpaque ? clusters(in: bounded, count: count) : coveredColors(in: bounded, count: count)
            return try accented(swatches.sorted { left, right in left.dominance > right.dominance })
        case nil: return nil
        }
    }

    private func coveredColors(in image: CIImage, count: Int) throws(DomainError<ImagingReason>) -> [ImagePalette.Swatch] {
        let sampled = try pixels(in: image, colorSpace: space)
        let visible = sampled.lazy.compactMap { pixel -> (SIMD3<Float>, Double)? in
            pixel.w > 0 && pixel.w.isFinite && pixel.x.isFinite && pixel.y.isFinite && pixel.z.isFinite ? (SIMD3(pixel.x, pixel.y, pixel.z), Double(pixel.w)) : nil
        }
        let weights = OrderedDictionary(visible, uniquingKeysWith: +)
        let coverage = weights.values.reduce(0, +)
        switch weights.count {
        case 0: return []
        case ...count: return weights.compactMap { color, weight in swatch(color, weight: Float(weight / coverage)) }
        case _ where count == 1:
            let sum = weights.reduce(SIMD3<Double>.zero) { total, entry in
                let weighted = SIMD3<Double>(entry.key) * entry.value
                return total + weighted
            }
            let mean = sum / coverage
            return swatch(SIMD3<Float>(mean), weight: 1).map { [$0] } ?? []
        case _ where coverage == Double(sampled.count): return try clusters(in: image, count: count)
        default:
            let visibleCount = visible.count
            let resampleCount = coverage == Double(visibleCount) ? visibleCount : Self.maximumDimension * Self.maximumDimension
            let offsets = weights.values.lazy.reductions(0.0, +).map { Int(($0 / coverage * Double(resampleCount)).rounded()) }
            let samples = zip(weights.keys, offsets.adjacentPairs()).lazy.flatMap { color, offsets in repeatElement(SIMD4(color, 1), count: offsets.1 - offsets.0) }
            return try clusters(in: row(from: Array(samples)), count: count)
        }
    }

    private func clusters(in image: CIImage, count: Int) throws(DomainError<ImagingReason>) -> [ImagePalette.Swatch] {
        let extent = image.extent
        let count = min(count, Int(extent.width * extent.height))
        let kmeans = CIFilter.kMeans()
        kmeans.inputImage = image
        kmeans.extent = extent
        kmeans.count = count
        kmeans.perceptual = true
        switch count > 1 ? kmeans.outputImage : nil {
        case let output? where output.extent.size == CGSize(width: count, height: 1):
            let colors = output.settingAlphaOne(in: output.extent)
            let weights = output.transformed(by: CGAffineTransform(translationX: output.extent.width, y: 0))
            let sampled = try pixels(in: colors.composited(over: weights), colorSpace: space)
            let swatches = zip(sampled.prefix(count), sampled.dropFirst(count)).compactMap { color, cluster in swatch(SIMD3(color.x, color.y, color.z), weight: cluster.w) }
            return try swatches.isEmpty ? average(in: image) : swatches
        default: return try average(in: image)
        }
    }

    private func average(in image: CIImage) throws(DomainError<ImagingReason>) -> [ImagePalette.Swatch] {
        let average = CIFilter.areaAverage()
        average.inputImage = image
        average.extent = image.extent
        switch average.outputImage {
        case let output? where output.extent.size == CGSize(width: 1, height: 1):
            let mean = try pixels(in: output, colorSpace: space).first
            return mean.flatMap { $0.w > 0 ? swatch(SIMD3($0.x, $0.y, $0.z), weight: 1) : nil }.map { [$0] } ?? []
        default: return []
        }
    }

    private func swatch(_ color: SIMD3<Float>, weight: Float) -> ImagePalette.Swatch? {
        weight.isFinite && weight > 0 && color.x.isFinite && color.y.isFinite && color.z.isFinite ? ImagePalette.Swatch(linearRGB: simd_clamp(color, .zero, .one), weight: weight) : nil
    }

    // --- [ACCENTS]

    private func accented(_ swatches: [ImagePalette.Swatch]) throws(DomainError<ImagingReason>) -> ImagePalette? {
        switch swatches.count {
        case 0: return nil
        case 1: return ImagePalette(swatches: swatches, dominant: swatches[0], accent: swatches[0], secondaryAccent: nil)
        default:
            let colors = row(from: swatches.map { SIMD4($0.linearRGB, 1) })
            let lab = try pixels(in: colors.convertingWorkingSpaceToLab(), colorSpace: nil)
            let scores = zip(swatches, lab).map { swatch, pixel in swatch.weight * hypot(pixel.y, pixel.z) }
            let ranked = scores.indices.sorted { left, right in scores[left] == scores[right] ? left < right : scores[left] > scores[right] }
            switch ranked.first {
            case let accent?:
                let reference = colors.cropped(to: CGRect(x: accent, y: 0, width: 1, height: 1)).clampedToExtent().cropped(to: colors.extent)
                let difference = CIFilter.labDeltaE()
                difference.inputImage = colors
                difference.image2 = reference
                let distances: [SIMD4<Float>] =
                    switch difference.outputImage {
                    case let output? where output.extent == colors.extent: try pixels(in: output, colorSpace: nil)
                    default: []
                    }
                let secondary = ranked.dropFirst().first { distances.indices.contains($0) && distances[$0].x >= Self.justNoticeableLabDeltaE }.map { swatches[$0] }
                return ImagePalette(swatches: swatches, dominant: swatches[0], accent: swatches[accent], secondaryAccent: secondary)
            case nil: return nil
            }
        }
    }

    // --- [SAMPLING]

    private func row(from pixels: [SIMD4<Float>]) -> CIImage {
        let bytes = pixels.withUnsafeBytes { buffer in unsafe Data(buffer) }
        return CIImage(bitmapData: bytes, bytesPerRow: bytes.count, size: CGSize(width: pixels.count, height: 1), format: .RGBAf, colorSpace: space)
    }

    private func pixels(in image: CIImage, colorSpace targetSpace: CGColorSpace?) throws(DomainError<ImagingReason>) -> [SIMD4<Float>] {
        let subject = "ImagePalette"
        try checkImagingCancellation(subject: subject)
        let extent = try image.extent.finitePixelExtent(subject: subject)
        let maximumPixels = Self.maximumDimension * Self.maximumDimension
        switch extent.width {
        case ...(maximumPixels / extent.height):
            let count = extent.width * extent.height
            let pixels = try DomainError<ImagingReason>.catching(subject: subject, as: { (error: any Error) in .renderFailed(error as NSError) }) {
                try unsafe Array<SIMD4<Float>>(unsafeUninitializedCapacity: count) { buffer, initialized in
                    try unsafe context.renderFloatRGBA(image, into: buffer.baseAddress.unsafelyUnwrapped, bounds: extent.integral, colorSpace: targetSpace, alphaMode: .unpremultiplied)
                    initialized = count
                }
            }
            try checkImagingCancellation(subject: subject)
            return pixels
        default: throw .init(subject: subject, reason: .invalidInput("image exceeds the palette sampling area"))
        }
    }
}
