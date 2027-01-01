public import Color
internal import Concurrency
public import CoreGraphics
@unsafe @preconcurrency public import CoreImage
public import ImagingLayout
internal import MemberwiseInit
public import Rendering
internal import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

public struct ImagePalette: Equatable, Sendable {
    @MemberwiseInit(.public) public struct Swatch: Equatable, Sendable {
        public let linearRGB: SIMD3<Float>
        public let weight: Float
        public var place: SIMD2<Float> = .init(repeating: 0.5)

        public var lightAccent: imaging_light_accent { .init(place: .init(x: place.x, y: place.y), color: .init(linearRGB)) }
        public var color: PerceptualColor { PerceptualColor(gamut: .sRGB, linear: SIMD3(linearRGB)) }
        public var relativeLuminance: Double { color.luminance }
        public var prefersLightForeground: Bool { color.prefersLightForeground }

        public var cgColor: CGColor? {
            PixelColorSpace.extendedLinearSRGB.cgColorSpace.flatMap { space in
                CGColor(headroom: 0, colorSpace: space, red: CGFloat(linearRGB.x), green: CGFloat(linearRGB.y), blue: CGFloat(linearRGB.z), alpha: 1)
            }
        }

        fileprivate var dominance: (Float, Float, Float, Float) { (weight, linearRGB.x, linearRGB.y, linearRGB.z) }
    }

    @MemberwiseInit(.public) public struct Sampling: Equatable, Sendable {
        public var longestSide: Int = 1_024
        public var turns: UInt32 = 16
        public var isPerceptual: Bool = true
        public var minimumDeltaE: Double = 2
        public var samples: UInt32 = 0

        fileprivate func palette(count: Int) throws(RenderingError) -> imaging_palette {
            try RenderingError.require(longestSide > 0 && minimumDeltaE.isFinite && minimumDeltaE >= 0, .parameters)
            let limit = Int(imaging_palette_limit)
            try RenderingError.require((1...limit).contains(count), .capacity(count, limit: limit))
            let palette = imaging_palette(count: UInt32(count), turns: turns, perceived: isPerceptual ? 1 : 0, gamut: shading_color_gamut(.sRGB))
            try RenderingError.require(none: palette.refusals)
            return palette
        }
    }

    public let swatches: [Swatch]
    public let dominant: Swatch
    public let accent: Swatch
    public let secondaryAccent: Swatch?

    private init?(_ swatches: [Swatch], minimumDeltaE: Double) {
        let ranked = swatches.map { swatch in
            let lab = swatch.color.cieLab
            return (swatch: swatch, vividness: Double(swatch.weight) * hypot(lab.y, lab.z))
        }.sorted { left, right in left.vividness > right.vividness }
        switch (swatches.first, ranked.first?.swatch) {
        case (let dominant?, let accent?):
            let secondary = ranked.dropFirst().first { $0.swatch.color.deltaE(to: accent.color, method: .cie2000) >= minimumDeltaE }
            (self.swatches, self.dominant, self.accent, secondaryAccent) = (swatches, dominant, accent, secondary?.swatch)
        default: return nil
        }
    }

    @concurrent public static func extract(from image: CIImage, count: Int = 5, sampling: Sampling = .init(), using renderer: Renderer? = nil) async throws(RenderingError) -> Self? {
        try await extract(from: image, palette: sampling.palette(count: count), sampling: sampling, using: renderer)
    }

    private static func extract(from image: CIImage, palette: imaging_palette, sampling: Sampling, using renderer: Renderer?) async throws(RenderingError) -> Self? {
        try RenderingError.checkCancellation()
        switch image.extent {
        case let bounds where bounds.hasFinitePixels:
            let renderer = try renderer.orShared()
            let (fitted, width, height) = try image.fitted(longestSide: sampling.longestSide)
            let color = PixelContract(prefersDisplayP3: false, isDeep: BitmapLayout(holding: image).needsFullPrecision)
            let picture = try await renderer.imageContext(color: color).picture(of: fitted, width: width, height: height, fit: .stretched)
            var pixels = imaging_measured(.channels)
            pixels.coverage = 1
            let found = try await PictureMeasurement(rows: [pixels], palette: palette, samples: sampling.samples).answers(of: picture.texture, using: renderer).palette
            let swatches = found.map { color, share, place in Swatch(linearRGB: color, weight: share, place: place) }
            return Self(swatches.sorted { left, right in left.dominance > right.dominance }, minimumDeltaE: sampling.minimumDeltaE)
        case let bounds where bounds.isEmpty: return nil
        default: throw .unmet(.region)
        }
    }

    @concurrent public static func extract(from source: ImageSource, count: Int = 5, sampling: Sampling = .init(), using renderer: Renderer? = nil) async throws(RenderingError) -> Self? {
        let palette = try sampling.palette(count: count)
        let thumbnail = try await source.decode(longestSide: sampling.longestSide, allowsEmbedded: true)
        return try await extract(from: CIImage(cgImage: thumbnail), palette: palette, sampling: sampling, using: renderer)
    }
}
