import CoreGraphics
import CoreImage
import CoreImage.CIFilterBuiltins
import Foundation
import OrderedCollections
public import SwiftUI
import simd

// --- [MODELS] --------------------------------------------------------------------------

public nonisolated struct ImagePalette: Equatable, Sendable {
    // --- [SWATCHES]

    public struct Swatch: Equatable, Sendable {
        fileprivate let linearRGB: SIMD3<Float>
        public let weight: Float

        public var color: Color {
            Color(.sRGBLinear, red: Double(linearRGB.x), green: Double(linearRGB.y), blue: Double(linearRGB.z))
        }

        public var contrastingForeground: Color {
            let luminance = relativeLuminance(of: SIMD3<Double>(linearRGB))
            return prefersBlackForeground(over: luminance) ? .black : .white
        }

        fileprivate var dominance: (Float, Float, Float, Float) {
            (weight, linearRGB.x, linearRGB.y, linearRGB.z)
        }
    }

    public let dominant: Swatch
    public let accent: Swatch
    public let secondaryAccent: Swatch?

    // --- [EXTRACTION]

    @concurrent
    public static func extract(from source: ImageThumbnail) async throws -> Self? {
        let thumbnail = try await source.decode(maximumPixelDimension: ImagePaletteReduction.maximumDimension)
        try Task.checkCancellation()
        return try ImagePaletteReduction.shared?.palette(in: CIImage(cgImage: thumbnail))
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

private nonisolated struct ImagePaletteReduction: Sendable {
    // --- [RENDERING]

    static let maximumDimension = 64
    static let shared = Self()
    private let space: CGColorSpace
    private let context: CIContext

    private init?() {
        guard let space = CGColorSpace(name: CGColorSpace.extendedLinearSRGB) else { return nil }
        self.space = space
        context = CIContext(options: [.workingColorSpace: space, .cacheIntermediates: false, .outputPremultiplied: false])
    }

    private func row(from pixels: [SIMD4<Float>]) -> CIImage {
        let bytes = pixels.withUnsafeBytes { unsafe Data($0) }
        return CIImage(bitmapData: bytes, bytesPerRow: bytes.count, size: CGSize(width: pixels.count, height: 1), format: .RGBAf, colorSpace: space)
    }

    private func pixels(in image: CIImage) throws -> [SIMD4<Float>] {
        try Task.checkCancellation()
        let extent = image.extent
        let width = Int(extent.width)
        var pixels = Array(repeating: SIMD4<Float>.zero, count: width * Int(extent.height))
        pixels.withUnsafeMutableBytes { buffer in
            guard let base = buffer.baseAddress else { return }
            unsafe context.render(image, toBitmap: base, rowBytes: width * MemoryLayout<SIMD4<Float>>.stride, bounds: extent, format: .RGBAf, colorSpace: nil)
        }
        try Task.checkCancellation()
        return pixels
    }

    // --- [SAMPLING]

    private func coveredColors(in image: CIImage, with filter: any CIFilter & CIKMeans) throws -> [ImagePalette.Swatch] {
        let pixels = try pixels(in: image)
        let visible = pixels.reduce(into: (colors: OrderedDictionary<SIMD3<Float>, Double>(), count: 0)) { visible, pixel in
            guard pixel.w > 0, pixel.w.isFinite, pixel.x.isFinite, pixel.y.isFinite, pixel.z.isFinite else { return }
            visible.colors[SIMD3(pixel.x, pixel.y, pixel.z), default: 0] += Double(pixel.w)
            visible.count += 1
        }
        let coverage = visible.colors.values.reduce(0.0, +)
        guard coverage > 0 else { return [] }
        if visible.colors.count <= filter.count {
            return visible.colors.map { color, weight in
                ImagePalette.Swatch(linearRGB: color, weight: Float(weight / coverage))
            }
        }
        if coverage == Double(pixels.count) { return try clusterColors(in: image, with: filter) }

        let count = coverage == Double(visible.count) ? visible.count : Self.maximumDimension * Self.maximumDimension
        var samples: [SIMD4<Float>] = []
        samples.reserveCapacity(count)
        var cumulativeCoverage = 0.0
        for (color, weight) in visible.colors {
            cumulativeCoverage += weight
            let end = Int((cumulativeCoverage / coverage * Double(count)).rounded())
            samples.append(contentsOf: repeatElement(SIMD4(color, 1), count: end - samples.count))
        }
        return try clusterColors(in: row(from: samples), with: filter)
    }

    // --- [CLUSTERING]

    func palette(in image: CIImage) throws -> ImagePalette? {
        let extent = image.extent
        guard !extent.isEmpty, extent.width <= CGFloat(Self.maximumDimension), extent.height <= CGFloat(Self.maximumDimension) else { return nil }
        let clamp = CIFilter.colorClamp()
        clamp.inputImage = image
        guard let bounded = clamp.outputImage else { return nil }
        let filter = CIFilter.kMeans()
        let swatches = try image.isOpaque ? clusterColors(in: bounded, with: filter) : coveredColors(in: bounded, with: filter)
        guard let dominant = swatches.max(by: { left, right in left.dominance < right.dominance }) else { return nil }
        let ranked = try rankAccents(swatches)
        guard let accent = ranked.first else { return nil }
        let secondary = try distinctAccent(from: accent, among: ranked.dropFirst())
        return ImagePalette(dominant: dominant, accent: accent, secondaryAccent: secondary)
    }

    private func clusterColors(in image: CIImage, with filter: any CIFilter & CIKMeans) throws -> [ImagePalette.Swatch] {
        let extent = image.extent
        filter.inputImage = image
        filter.extent = extent
        filter.count = min(filter.count, Int(extent.width * extent.height))
        filter.perceptual = true
        if filter.count > 1, let output = filter.outputImage, output.extent.size == CGSize(width: filter.count, height: 1) {
            let colors = output.settingAlphaOne(in: output.extent)
            let weights = output.transformed(by: CGAffineTransform(translationX: output.extent.width, y: 0))
            let palette = try pixels(in: colors.composited(over: weights))
            let swatches = zip(palette.prefix(filter.count), palette.dropFirst(filter.count)).compactMap { color, cluster in
                swatch(color, weight: cluster.w)
            }
            if !swatches.isEmpty { return swatches }
        }
        return try averageSwatch(in: image).map { [$0] } ?? []
    }

    private func averageSwatch(in image: CIImage) throws -> ImagePalette.Swatch? {
        let average = CIFilter.areaAverage()
        average.inputImage = image
        average.extent = image.extent
        guard let output = average.outputImage, output.extent.size == CGSize(width: 1, height: 1), let mean = try pixels(in: output).first, mean.w > 0 else {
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

    private func rankAccents(_ swatches: [ImagePalette.Swatch]) throws -> [ImagePalette.Swatch] {
        if swatches.count < 2 { return swatches }
        let colors = row(from: swatches.map { swatch in SIMD4(swatch.linearRGB, 1) })
        let lab = try pixels(in: colors.convertingWorkingSpaceToLab())
        let scored: [(swatch: ImagePalette.Swatch, score: Float)] = zip(swatches, lab).map { swatch, pixel in
            (swatch, swatch.weight * hypot(pixel.y, pixel.z))
        }
        return scored.sorted { left, right in
            left.score == right.score ? left.swatch.dominance > right.swatch.dominance : left.score > right.score
        }.map(\.swatch)
    }

    private func distinctAccent(from accent: ImagePalette.Swatch, among candidates: ArraySlice<ImagePalette.Swatch>) throws -> ImagePalette.Swatch? {
        guard !candidates.isEmpty else { return nil }
        let colors = row(from: candidates.map { swatch in SIMD4(swatch.linearRGB, 1) })
        let reference = row(from: [SIMD4(accent.linearRGB, 1)]).clampedToExtent().cropped(to: colors.extent)
        let difference = CIFilter.labDeltaE()
        difference.inputImage = colors
        difference.image2 = reference
        guard let output = difference.outputImage, output.extent == colors.extent else { return nil }
        let distances = try pixels(in: output)
        let justNoticeableDifference: Float = 2
        return zip(candidates, distances).first { _, distance in distance.x >= justNoticeableDifference }?.0
    }
}
