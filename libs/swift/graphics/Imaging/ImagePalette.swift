internal import Color
public import CoreGraphics
@unsafe @preconcurrency public import CoreImage
internal import CoreImage.CIFilterBuiltins
public import Errors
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

        public var relativeLuminance: Double {
            PerceptualColor.relativeLuminance(linearSRGB: SIMD3<Double>(linearRGB))
        }

        public var prefersLightForeground: Bool {
            PerceptualColor.prefersLightForeground(linearSRGB: SIMD3<Double>(linearRGB))
        }

        public var cgColor: CGColor? {
            guard let space = ImagingContextCache.linearSRGBSpace else { return nil }
            let components: [CGFloat] = [CGFloat(linearRGB.x), CGFloat(linearRGB.y), CGFloat(linearRGB.z), 1]
            return components.withUnsafeBufferPointer { buffer in
                unsafe buffer.baseAddress.flatMap { address in
                    unsafe CGColor(colorSpace: space, components: address)
                }
            }
        }

        fileprivate var dominance: (Float, Float, Float, Float) {
            (weight, linearRGB.x, linearRGB.y, linearRGB.z)
        }
    }

    // --- [PROPERTIES]

    public let swatches: [Swatch]
    public let dominant: Swatch
    public let accent: Swatch
    public let secondaryAccent: Swatch?

    // --- [EXTRACTION]

    public static func extract(
        from image: CIImage,
        count: Int = 5,
        context: CIContext? = nil,
    ) throws(DomainError<ImagingReason>) -> Self? {
        try ImagePaletteExtractor(context: context)?.palette(in: image, requestedCount: count)
    }

    @concurrent
    public static func extract(
        from source: ImageThumbnail,
        count: Int = 5,
        queue: ImagingQueue? = nil,
    ) async throws(DomainError<ImagingReason>) -> Self? {
        let thumbnail = try await source.decode(maximumPixelDimension: ImagePaletteExtractor.maximumDimension)
        try checkImagingCancellation(subject: "ImagePalette")
        return try extract(from: CIImage(cgImage: thumbnail), count: count, context: queue?.ciContext)
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

private struct ImagePaletteExtractor: Sendable {
    // --- [CONSTANTS]

    static let maximumDimension = 64
    private static let justNoticeableLabDeltaE: Float = 2

    // --- [STATE]

    private let space: CGColorSpace
    private let context: CIContext

    init?(context: CIContext?) {
        guard let space = ImagingContextCache.linearSRGBSpace, let context = context ?? ImagingContextCache.linearSRGBUnpremultiplied else { return nil }
        self.space = space
        self.context = context
    }

    // --- [CLUSTERING]

    func palette(in image: CIImage, requestedCount: Int) throws(DomainError<ImagingReason>) -> ImagePalette? {
        let extent = image.extent
        guard !extent.isNull, !extent.isEmpty else { return nil }
        guard !extent.isInfinite, extent.width.isFinite, extent.height.isFinite else {
            throw DomainError<ImagingReason>(subject: "ImagePalette", reason: .invalidInput("non-finite image extent"))
        }
        let boundedDimension = CGFloat(Self.maximumDimension)
        let prepared: CIImage =
            if extent.width > boundedDimension || extent.height > boundedDimension {
                image.transformed(
                    by: CGAffineTransform(
                        scaleX: min(1, boundedDimension / extent.width),
                        y: min(1, boundedDimension / extent.height),
                    ),
                    highQualityDownsample: true,
                )
            } else {
                image
            }
        let clamp = CIFilter.colorClamp()
        clamp.inputImage = prepared
        guard let bounded = clamp.outputImage else { return nil }
        let clusterCount = max(1, min(requestedCount, 16))
        let filter = CIFilter.kMeans()
        filter.count = clusterCount
        let extracted = try bounded.isOpaque ? clusterColors(in: bounded, with: filter) : coveredColors(in: bounded, with: filter)
        let sortedSwatches = extracted.sorted { left, right in left.dominance > right.dominance }
        guard let dominant = sortedSwatches.first else { return nil }
        let ranked = try rankAccents(sortedSwatches)
        guard let accent = ranked.first else { return nil }
        let secondary = try distinctAccent(from: accent, among: ranked.dropFirst())
        return ImagePalette(swatches: sortedSwatches, dominant: dominant, accent: accent, secondaryAccent: secondary)
    }

    // --- [SAMPLING]

    private func row(from pixels: [SIMD4<Float>]) -> CIImage {
        let bytes = pixels.withUnsafeBytes { buffer in unsafe Data(buffer) }
        return CIImage(bitmapData: bytes, bytesPerRow: bytes.count, size: CGSize(width: pixels.count, height: 1), format: .RGBAf, colorSpace: space)
    }

    private func pixels(in image: CIImage, colorSpace targetSpace: CGColorSpace?) throws(DomainError<ImagingReason>) -> [SIMD4<Float>] {
        try checkImagingCancellation(subject: "ImagePalette")
        let extent = image.extent
        guard extent.isFiniteNonEmpty else { return [] }
        let width = Int(extent.width)
        let height = Int(extent.height)
        let (pixelCount, countOverflow) = width.multipliedReportingOverflow(by: height)
        let (rowBytes, rowOverflow) = width.multipliedReportingOverflow(by: MemoryLayout<SIMD4<Float>>.stride)
        guard !countOverflow, !rowOverflow, width > 0, height > 0 else { return [] }
        var pixels = Array(repeating: SIMD4<Float>.zero, count: pixelCount)
        try pixels.withUnsafeMutableBufferPointer { buffer throws(DomainError<ImagingReason>) in
            guard let base = buffer.baseAddress else { return }
            let destination = unsafe CIRenderDestination(bitmapData: UnsafeMutableRawPointer(base), width: width, height: height, bytesPerRow: rowBytes, format: .RGBAf)
            destination.alphaMode = .unpremultiplied
            destination.colorSpace = targetSpace
            destination.isFlipped = true
            do {
                let task = try context.startTask(toRender: image, from: extent, to: destination, at: .zero)
                _ = try task.waitUntilCompleted()
            } catch {
                throw DomainError<ImagingReason>(subject: "ImagePalette", reason: .renderFailed(error as NSError))
            }
        }
        try checkImagingCancellation(subject: "ImagePalette")
        return pixels
    }

    private func coveredColors(in image: CIImage, with filter: any CIFilter & CIKMeans) throws(DomainError<ImagingReason>) -> [ImagePalette.Swatch] {
        let sampled = try pixels(in: image, colorSpace: space)
        let visibleEntries: [(SIMD3<Float>, Double)] = sampled.compactMap { pixel in
            guard pixel.w > 0, pixel.w.isFinite, pixel.x.isFinite, pixel.y.isFinite, pixel.z.isFinite else { return nil }
            return (SIMD3(pixel.x, pixel.y, pixel.z), Double(pixel.w))
        }
        let colorWeights = OrderedDictionary(visibleEntries, uniquingKeysWith: +)
        let coverage = colorWeights.values.reduce(0, +)
        guard coverage > 0 else { return [] }
        if colorWeights.count <= filter.count {
            return colorWeights.compactMap { color, weight in
                swatch(SIMD4(color, 1), weight: Float(weight / coverage))
            }
        }
        if coverage == Double(sampled.count) {
            return try clusterColors(in: image, with: filter)
        }
        let targetCount = coverage == Double(visibleEntries.count) ? visibleEntries.count : Self.maximumDimension * Self.maximumDimension
        let elements = Array(colorWeights)
        let expanded: [SIMD4<Float>] = Array(
            sequence(state: (index: 0, cumulative: 0.0, emitted: 0)) { state -> Repeated<SIMD4<Float>>? in
                guard state.index < elements.count else { return nil }
                let entry = elements[state.index]
                state.index += 1
                state.cumulative += entry.value
                let end = Int((state.cumulative / coverage * Double(targetCount)).rounded())
                let count = max(0, end - state.emitted)
                state.emitted += count
                return repeatElement(SIMD4(entry.key, 1), count: count)
            }.joined()
        )
        return try clusterColors(in: row(from: expanded), with: filter)
    }

    private func clusterColors(in image: CIImage, with filter: any CIFilter & CIKMeans) throws(DomainError<ImagingReason>) -> [ImagePalette.Swatch] {
        let extent = image.extent
        filter.inputImage = image
        filter.extent = extent
        filter.count = max(1, min(filter.count, Int(extent.width * extent.height)))
        filter.perceptual = true
        if filter.count > 1, let output = filter.outputImage, output.extent.size == CGSize(width: filter.count, height: 1) {
            let colors = output.settingAlphaOne(in: output.extent)
            let weights = output.transformed(by: CGAffineTransform(translationX: output.extent.width, y: 0))
            let palette = try pixels(in: colors.composited(over: weights), colorSpace: space)
            let swatches = zip(palette.prefix(filter.count), palette.dropFirst(filter.count)).compactMap { color, cluster in
                swatch(color, weight: cluster.w)
            }
            if !swatches.isEmpty { return swatches }
        }
        return try averageSwatch(in: image).map { average in [average] } ?? []
    }

    private func averageSwatch(in image: CIImage) throws(DomainError<ImagingReason>) -> ImagePalette.Swatch? {
        let average = CIFilter.areaAverage()
        average.inputImage = image
        average.extent = image.extent
        guard let output = average.outputImage, output.extent.size == CGSize(width: 1, height: 1), let mean = try pixels(in: output, colorSpace: space).first, mean.w > 0 else {
            return nil
        }
        return swatch(mean, weight: 1)
    }

    private func swatch(_ color: SIMD4<Float>, weight: Float) -> ImagePalette.Swatch? {
        guard weight.isFinite, weight > 0, color.x.isFinite, color.y.isFinite, color.z.isFinite else { return nil }
        let channels = simd_clamp(SIMD3(color.x, color.y, color.z), .zero, SIMD3(repeating: 1))
        return ImagePalette.Swatch(linearRGB: channels, weight: weight)
    }

    // --- [ACCENTS]

    private func rankAccents(_ swatches: [ImagePalette.Swatch]) throws(DomainError<ImagingReason>) -> [ImagePalette.Swatch] {
        guard swatches.count >= 2 else { return swatches }
        let colors = row(from: swatches.map { entry in SIMD4(entry.linearRGB, 1) })
        let lab = try pixels(in: colors.convertingWorkingSpaceToLab(), colorSpace: nil)
        let scored: [(swatch: ImagePalette.Swatch, score: Float)] = zip(swatches, lab).map { entry, pixel in
            (entry, entry.weight * hypot(pixel.y, pixel.z))
        }
        return scored.sorted { left, right in
            left.score == right.score ? left.swatch.dominance > right.swatch.dominance : left.score > right.score
        }.map(\.swatch)
    }

    private func distinctAccent(from accent: ImagePalette.Swatch, among candidates: ArraySlice<ImagePalette.Swatch>) throws(DomainError<ImagingReason>) -> ImagePalette.Swatch? {
        guard !candidates.isEmpty else { return nil }
        let colors = row(from: candidates.map { entry in SIMD4(entry.linearRGB, 1) })
        let reference = row(from: [SIMD4(accent.linearRGB, 1)]).clampedToExtent().cropped(to: colors.extent)
        let difference = CIFilter.labDeltaE()
        difference.inputImage = colors
        difference.image2 = reference
        guard let output = difference.outputImage, output.extent == colors.extent else { return nil }
        let distances = try pixels(in: output, colorSpace: nil)
        return zip(candidates, distances).first { _, distance in distance.x >= Self.justNoticeableLabDeltaE }?.0
    }
}
