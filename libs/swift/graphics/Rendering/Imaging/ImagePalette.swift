internal import Algorithms
internal import Color
internal import Concurrency
public import CoreGraphics
@unsafe @preconcurrency public import CoreImage
internal import CoreImage.CIFilterBuiltins
internal import Foundation
internal import MemberwiseInit
internal import OrderedCollections
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

public struct ImagePalette: Equatable, Sendable {
    @MemberwiseInit(.public) public struct Swatch: Equatable, Sendable {
        public let linearRGB: SIMD3<Float>
        public let weight: Float

        fileprivate var color: PerceptualColor { PerceptualColor(gamut: .sRGB, linear: SIMD3(linearRGB)) }

        public var relativeLuminance: Double { color.luminance }

        public var prefersLightForeground: Bool { color.prefersLightForeground }

        public var cgColor: CGColor? {
            ImagingContextCache.linearSRGBSpace.flatMap { space in CGColor(headroom: 0, colorSpace: space, red: CGFloat(linearRGB.x), green: CGFloat(linearRGB.y), blue: CGFloat(linearRGB.z), alpha: 1)
            }
        }

        fileprivate var dominance: (Float, Float, Float, Float) { (weight, linearRGB.x, linearRGB.y, linearRGB.z) }
    }

    public let swatches: [Swatch]
    public let dominant: Swatch
    public let accent: Swatch
    public let secondaryAccent: Swatch?

    public static func extract(from image: CIImage, count: Int = 5, context: CIContext? = nil) async throws(RenderingError) -> Self? {
        switch image.extent {
        case let bounds where bounds.hasFinitePixels: try await ImagePaletteExtractor(context: context)?.palette(in: image, extent: bounds, count: min(max(1, count), 16))
        case let bounds where bounds.isEmpty: nil
        default: throw .unmet(.region)
        }
    }

    @concurrent public static func extract(from source: ImageSource, count: Int = 5, queue: ImagingQueue? = nil) async throws(RenderingError) -> Self? {
        let thumbnail = try await source.decode(maximumPixelDimension: ImagePaletteExtractor.maximumDimension, allowsEmbedded: true)
        try RenderingError.checkCancellation()
        return try await extract(from: CIImage(cgImage: thumbnail), count: count, context: queue?.ciContext)
    }
}

private struct ImagePaletteExtractor: Sendable {
    static let maximumDimension = 64
    private static let noticeableDifference: Double = 2
    private let space: CGColorSpace
    private let context: CIContext

    init?(context: CIContext?) {
        switch (ImagingContextCache.linearSRGBSpace, context ?? ImagingContextCache.linearSRGBUnpremultiplied) {
        case (let space?, let context?): (self.space, self.context) = (space, context)
        default: return nil
        }
    }

    // --- [SWATCHES]

    func palette(in image: CIImage, extent: CGRect, count: Int) async throws(RenderingError) -> ImagePalette? {
        let maximum = CGFloat(Self.maximumDimension)
        let target = CGSize(width: min(maximum, extent.width.rounded(.up)), height: min(maximum, extent.height.rounded(.up)))
        let scaleX = target.width / extent.width
        let scaleY = target.height / extent.height
        let transform = CGAffineTransform(translationX: -extent.minX, y: -extent.minY).concatenating(CGAffineTransform(scaleX: scaleX, y: scaleY))
        let prepared = image.transformed(by: transform, highQualityDownsample: true).cropped(to: CGRect(origin: .zero, size: target))
        let clamp = CIFilter.colorClamp()
        clamp.inputImage = prepared
        switch clamp.outputImage {
        case let bounded?:
            let swatches = try await prepared.isOpaque ? clusters(in: bounded, count: count) : coveredColors(in: bounded, count: count)
            return accented(swatches.sorted { left, right in left.dominance > right.dominance })
        case nil: return nil
        }
    }

    private func coveredColors(in image: CIImage, count: Int) async throws(RenderingError) -> [ImagePalette.Swatch] {
        let sampled = try await pixels(in: image)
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
        case _ where coverage == Double(sampled.count): return try await clusters(in: image, count: count)
        default:
            let visibleCount = visible.count
            let resampleCount = coverage == Double(visibleCount) ? visibleCount : Self.maximumDimension * Self.maximumDimension
            let scale = Double(resampleCount) / coverage
            let totals = weights.values.reductions(0) { (total: Double, weight: Double) -> Double in total + weight }
            let offsets = totals.map { (total: Double) -> Int in Int((total * scale).rounded()) }
            let samples = zip(weights.keys, offsets.adjacentPairs()).lazy.flatMap { color, offsets in repeatElement(SIMD4(color, 1), count: offsets.1 - offsets.0) }
            return try await clusters(in: row(from: Array(samples)), count: count)
        }
    }

    private func clusters(in image: CIImage, count: Int) async throws(RenderingError) -> [ImagePalette.Swatch] {
        let extent = image.extent
        let count = min(count, Int(extent.width * extent.height))
        let kmeans = CIFilter.kMeans()
        kmeans.inputImage = image
        kmeans.extent = extent
        kmeans.count = count
        kmeans.perceptual = true
        switch count > 1 ? kmeans.outputImage : nil {
        case let output? where output.extent.size == CGSize(width: count, height: 1):
            let centers = try await swatches(in: output.settingAlphaOne(in: output.extent))
            let places = centers.map(\.color.oklab)
            let members = try await swatches(in: image).compactMap { pixel in
                let place = pixel.color.oklab
                return places.indices.min { left, right in simd_distance_squared(places[left], place) < simd_distance_squared(places[right], place) }
            }
            let counts = Dictionary(members.map { member in (member, 1) }, uniquingKeysWith: +)
            let clusters = counts.compactMap { member, count in swatch(centers[member].linearRGB, weight: Float(count) / Float(members.count)) }
            return try await clusters.isEmpty ? average(in: image) : clusters
        default: return try await average(in: image)
        }
    }

    private func average(in image: CIImage) async throws(RenderingError) -> [ImagePalette.Swatch] {
        let average = CIFilter.areaAverage()
        average.inputImage = image
        average.extent = image.extent
        switch average.outputImage {
        case let output? where output.extent.size == CGSize(width: 1, height: 1):
            let mean = try await pixels(in: output).first
            return mean.flatMap { $0.w > 0 ? swatch(SIMD3($0.x, $0.y, $0.z), weight: 1) : nil }.map { [$0] } ?? []
        default: return []
        }
    }

    private func swatches(in image: CIImage) async throws(RenderingError) -> [ImagePalette.Swatch] {
        try await pixels(in: image).compactMap { pixel in swatch(SIMD3(pixel.x, pixel.y, pixel.z), weight: 1) }
    }

    private func swatch(_ color: SIMD3<Float>, weight: Float) -> ImagePalette.Swatch? {
        weight.isFinite && weight > 0 && color.x.isFinite && color.y.isFinite && color.z.isFinite ? ImagePalette.Swatch(linearRGB: simd_clamp(color, .zero, .one), weight: weight) : nil
    }

    private func accented(_ swatches: [ImagePalette.Swatch]) -> ImagePalette? {
        let vividness = swatches.map { swatch in
            let lab = swatch.color.cieLab
            return Double(swatch.weight) * hypot(lab.y, lab.z)
        }
        let ranked = swatches.indices.sorted { left, right in (vividness[left], -left) > (vividness[right], -right) }.map { index in swatches[index] }
        return zip(swatches, ranked).first { _ in true }.map { dominant, accent in
            let secondary = ranked.dropFirst().first { swatch in swatch.color.deltaE(to: accent.color, method: .cie2000) >= Self.noticeableDifference }
            return ImagePalette(swatches: swatches, dominant: dominant, accent: accent, secondaryAccent: secondary)
        }
    }

    // --- [SAMPLING]

    private func row(from pixels: [SIMD4<Float>]) -> CIImage {
        let bytes = pixels.withUnsafeBytes { buffer in unsafe Data(buffer) }
        return CIImage(bitmapData: bytes, bytesPerRow: bytes.count, size: CGSize(width: pixels.count, height: 1), format: .RGBAf, colorSpace: space)
    }

    private func pixels(in image: CIImage) async throws(RenderingError) -> [SIMD4<Float>] {
        try RenderingError.checkCancellation()
        let limit = Self.maximumDimension * Self.maximumDimension
        let (_, width, height) = try image.extent.finitePixelExtent()
        try RenderingError.require(width <= limit / height, .capacity(width, limit: limit / height))
        return try await context.floatPixels(of: image, in: image.extent, colorSpace: space, alphaMode: .unpremultiplied)
    }
}
