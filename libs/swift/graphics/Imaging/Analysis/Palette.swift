internal import Color
internal import Concurrency
public import CoreGraphics
@unsafe @preconcurrency public import CoreImage
internal import ImagingLayout
internal import MemberwiseInit
public import Rendering
internal import ShadingLayout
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

    // --- [EXTRACTION]

    public static func extract(from image: CIImage, count: Int = 5, sampling: Sampling = .init(), using renderer: Renderer? = nil) async throws(RenderingError) -> Self? {
        switch image.extent {
        case let bounds where bounds.hasFinitePixels:
            let renderer =
                switch renderer {
                case let renderer?: renderer
                case nil: try Renderer.shared
                }
            let (fitted, width, height) = try image.fitted(longestSide: sampling.longestSide)
            let picture = try await renderer.imageContext(color: PixelContract(prefersDisplayP3: false)).picture(of: fitted, width: width, height: height, fit: .stretched)
            var pixels = imaging_measured(.channels)
            pixels.coverage = 1
            let palette = imaging_palette(count: UInt32(clamping: count), turns: sampling.turns, perceived: sampling.isPerceptual ? 1 : 0, gamut: shading_color_gamut(.sRGB)).held
            let found = try await PictureMeasurement(rows: [pixels], palette: palette).answers(of: picture.texture, using: renderer).palette
            let swatches = found.map { color, share, _ in Swatch(linearRGB: simd_clamp(color, .zero, .one), weight: share) }
            return Self(swatches.sorted { left, right in left.dominance > right.dominance }, minimumDeltaE: sampling.minimumDeltaE)
        case let bounds where bounds.isEmpty: return nil
        default: throw .unmet(.region)
        }
    }

    @concurrent public static func extract(from source: ImageSource, count: Int = 5, sampling: Sampling = .init(), using renderer: Renderer? = nil) async throws(RenderingError) -> Self? {
        let thumbnail = try await source.decode(longestSide: sampling.longestSide, allowsEmbedded: true)
        return try await extract(from: CIImage(cgImage: thumbnail), count: count, sampling: sampling, using: renderer)
    }
}
