internal import Color
public import CoreGraphics
public import Interface
@unsafe @preconcurrency internal import Metal
public import Rendering
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct EffectDriver: OptionSet, Hashable, Sendable {
    public let rawValue: UInt8

    public init(rawValue: UInt8) { self.rawValue = rawValue }

    public static let clock = Self(rawValue: 1 << 0)
    public static let hover = Self(rawValue: 1 << 1)
    public static let drag = Self(rawValue: 1 << 2)

    public static let interactive: Self = [.clock, .hover, .drag]
}

// --- [MODELS] --------------------------------------------------------------------------

public struct EffectContext: Equatable, Sendable {
    fileprivate struct ResolvedColor: Equatable, Hashable, Sendable {
        let sRGB: SIMD4<Float>
        let displayP3: SIMD4<Float>

        init(_ color: Color.ResolvedHDR) {
            sRGB = SIMD4(color.linearRed, color.linearGreen, color.linearBlue, color.opacity)
            let rgb = SIMD3(Double(color.linearRed), Double(color.linearGreen), Double(color.linearBlue))
            displayP3 = SIMD4(SIMD3<Float>(ColorGamut.sRGB.convertLinear(rgb, to: .displayP3)), color.opacity)
        }
    }

    public struct ContentIdentity: Equatable, Hashable, Sendable {
        public let theme: ThemeUniforms
        public let appearance: ResolvedAppearance
        public let pixelLength: CGFloat
        public let isRTL: Bool
        public let destination: PixelColorSpace
        fileprivate let resolvedColors: [Color: ResolvedColor]

        fileprivate init(
            theme: ThemeUniforms, appearance: ResolvedAppearance, pixelLength: CGFloat, isRTL: Bool, destination: PixelColorSpace, resolvedColors: [Color: ResolvedColor]
        ) {
            self.theme = theme
            self.appearance = appearance
            self.pixelLength = pixelLength
            self.isRTL = isRTL
            self.destination = destination
            self.resolvedColors = resolvedColors
        }
    }

    public struct FrameTiming: Equatable, Sendable {
        public let presentationTimestamp: Double
        public let submissionDeadline: Double?
        public let elapsed: Double
        public let nominalInterval: Double?

        public init(presentationTimestamp: Double, submissionDeadline: Double?, elapsed: Double, nominalInterval: Double? = nil) {
            self.presentationTimestamp = presentationTimestamp.isFinite ? presentationTimestamp : 0
            self.submissionDeadline = submissionDeadline.flatMap { value in value.isFinite ? value : nil }
            self.elapsed = elapsed.isFinite ? max(elapsed, 0) : 0
            self.nominalInterval = nominalInterval.flatMap { value in value.isFinite && value > 0 ? value : nil }
        }

        public init(presentationTimestamp: Double, elapsed: Double, nominalInterval: Double? = nil) {
            self.init(presentationTimestamp: presentationTimestamp, submissionDeadline: nil, elapsed: elapsed, nominalInterval: nominalInterval)
        }

        public var gpuBudget: Double? {
            submissionDeadline.flatMap { deadline in
                let budget = presentationTimestamp - deadline
                return budget.isFinite && budget > 0 ? budget : nil
            }
        }

        public func clampedElapsed(maximum: Double) -> Double { maximum.isFinite && maximum > 0 ? min(elapsed, maximum) : elapsed }

        public func remainingUntilDeadline(at timestamp: Double) -> Double? {
            submissionDeadline.flatMap { deadline in
                let remaining = deadline - timestamp
                return remaining.isFinite ? max(0, remaining) : nil
            }
        }
    }

    public static let idle = Self()
    private static let linearDisplayP3 = PixelColorSpace.extendedLinearDisplayP3.cgColorSpace

    public let interaction: SurfaceInteraction
    public let time: Double
    public let theme: ThemeUniforms
    public let appearance: ResolvedAppearance
    public let pixelLength: CGFloat
    public let isRTL: Bool
    public let destination: PixelColorSpace
    public let frameTiming: FrameTiming?
    private let resolvedColors: [Color: ResolvedColor]

    public var colorScheme: ColorScheme { appearance.colorScheme }
    public var contrast: ColorSchemeContrast { appearance.contrast }
    public var reduceTransparency: Bool { appearance.reduceTransparency }

    public var contentIdentity: ContentIdentity {
        ContentIdentity(theme: theme, appearance: appearance, pixelLength: pixelLength, isRTL: isRTL, destination: destination, resolvedColors: resolvedColors)
    }

    public init(
        interaction: SurfaceInteraction = .idle, time: Double = 0, theme: ThemeUniforms? = nil, colorScheme: ColorScheme = .dark, contrast: ColorSchemeContrast = .standard, pixelLength: CGFloat = 1,
        reduceTransparency: Bool = false, isRTL: Bool = false, destination: PixelColorSpace = .extendedLinearDisplayP3, frameTiming: FrameTiming? = nil
    ) {
        let validPixelLength = pixelLength.isFinite && pixelLength > 0 ? pixelLength : 1
        let resolvedAppearance = ResolvedAppearance(colorScheme: colorScheme, contrast: contrast, displayScale: 1 / validPixelLength, reduceTransparency: reduceTransparency)
        self.init(
            interaction: interaction, time: time, theme: theme ?? Theme.default.uniforms(colorScheme: colorScheme, contrast: contrast, pixelLength: validPixelLength), appearance: resolvedAppearance,
            pixelLength: validPixelLength, isRTL: isRTL, destination: destination, frameTiming: frameTiming, resolvedColors: [:])
    }

    public init(
        appearance: ResolvedAppearance, interaction: SurfaceInteraction = .idle, time: Double = 0, theme: ThemeUniforms? = nil, isRTL: Bool = false,
        destination: PixelColorSpace = .extendedLinearDisplayP3, frameTiming: FrameTiming? = nil
    ) {
        self.init(
            interaction: interaction, time: time, theme: theme ?? Theme.default.resolved(for: appearance).uniforms, appearance: appearance, pixelLength: appearance.pixelLength, isRTL: isRTL,
            destination: destination, frameTiming: frameTiming, resolvedColors: [:])
    }

    private init(
        interaction: SurfaceInteraction, time: Double, theme: ThemeUniforms, appearance: ResolvedAppearance, pixelLength: CGFloat, isRTL: Bool, destination: PixelColorSpace,
        frameTiming: FrameTiming?, resolvedColors: [Color: ResolvedColor]
    ) {
        self.interaction = interaction
        self.time = time.isFinite ? time : 0
        self.theme = theme
        self.appearance = appearance
        self.pixelLength = pixelLength.isFinite && pixelLength > 0 ? pixelLength : 1
        self.isRTL = isRTL
        self.destination = destination
        self.frameTiming = frameTiming
        self.resolvedColors = resolvedColors
    }

    @MainActor public init(environment: EnvironmentValues, interaction: SurfaceInteraction? = nil, time: Double = 0, authoredColors: Set<Color> = []) {
        self.init(resolving: environment, authoredColors: authoredColors, interaction: interaction ?? environment.surfaceInteractionChannel?.current ?? .idle, time: time)
    }

    internal init(resolving environment: EnvironmentValues, authoredColors: Set<Color>, interaction: SurfaceInteraction = .idle, time: Double = 0) {
        let resolvedAppearance = environment.resolvedAppearance
        let pixel = environment.pixelLength.isFinite && environment.pixelLength > 0 ? environment.pixelLength : resolvedAppearance.pixelLength
        let colors = Dictionary(uniqueKeysWithValues: authoredColors.map { color in (color, ResolvedColor(resolvedAppearance.resolveHDR(color, in: environment))) })
        self.init(
            interaction: interaction, time: time, theme: environment.resolvedTheme.uniforms, appearance: resolvedAppearance, pixelLength: pixel,
            isRTL: environment.layoutDirection == .rightToLeft, destination: .extendedLinearDisplayP3, frameTiming: nil, resolvedColors: colors)
    }

    public func isContentEqual(to other: Self) -> Bool { contentIdentity == other.contentIdentity }

    internal func size(of texture: any MTLTexture) -> CGSize { CGSize(width: CGFloat(texture.width) * pixelLength, height: CGFloat(texture.height) * pixelLength) }

    internal func withTime(_ newTime: Double, destination: PixelColorSpace? = nil, interaction: SurfaceInteraction? = nil, frameTiming: FrameTiming? = nil, pixelLength: CGFloat? = nil) -> Self {
        let nextPixel = pixelLength.flatMap { value in value.isFinite && value > 0 ? value : nil } ?? self.pixelLength
        let nextAppearance =
            nextPixel == self.pixelLength
            ? appearance
            : ResolvedAppearance(
                colorScheme: appearance.colorScheme, contrast: appearance.contrast, displayScale: 1 / nextPixel, dynamicRange: appearance.dynamicRange,
                reduceTransparency: appearance.reduceTransparency, differentiateWithoutColor: appearance.differentiateWithoutColor)
        return Self(
            interaction: interaction ?? self.interaction, time: newTime, theme: theme, appearance: nextAppearance, pixelLength: nextPixel, isRTL: isRTL,
            destination: destination ?? self.destination, frameTiming: frameTiming ?? self.frameTiming, resolvedColors: resolvedColors)
    }

    internal func resolveLinearSRGB(_ color: Color) -> SIMD4<Float> {
        switch resolvedColors[color] {
        case let cached?: cached.sRGB
        case nil:
            {
                let resolved = appearance.resolveHDR(color)
                return SIMD4(resolved.linearRed, resolved.linearGreen, resolved.linearBlue, resolved.opacity)
            }()
        }
    }

    public func resolveRGBA(_ color: Color) -> SIMD4<Float> { resolvedColors[color]?.displayP3 ?? ResolvedColor(appearance.resolveHDR(color)).displayP3 }

    public func themeColor(_ token: KeyPath<ThemeUniforms, SIMD4<Float>>) -> Color { Self.color(inLinearDisplayP3: theme[keyPath: token]) }

    internal static func color(inLinearDisplayP3 rgba: SIMD4<Float>) -> Color { cgColor(rgba, in: linearDisplayP3).map(Color.init(cgColor:)) ?? .clear }

    internal static func convertLinearDisplayP3(_ rgba: SIMD4<Float>, to destination: PixelColorSpace) -> SIMD4<Float> {
        let gamut: ColorGamut = destination.linear == .extendedLinearDisplayP3 ? .displayP3 : .sRGB
        let input = SIMD3(Double(rgba.x), Double(rgba.y), Double(rgba.z))
        let linear = ColorGamut.displayP3.convertLinear(input, to: gamut)
        let output = destination == destination.linear ? linear : gamut.encodeTransfer(linear)
        return SIMD4(SIMD3<Float>(output), rgba.w)
    }

    private static func cgColor(_ rgba: SIMD4<Float>, in space: CGColorSpace?) -> CGColor? {
        let components = [CGFloat(rgba.x), CGFloat(rgba.y), CGFloat(rgba.z), CGFloat(rgba.w)]
        return space.flatMap { unsafe CGColor(colorSpace: $0, components: components) }
    }

    internal func resolveColor(_ color: Color?, fallback: KeyPath<ThemeUniforms, SIMD4<Float>>) -> SIMD4<Float> { color.map(resolveRGBA) ?? theme[keyPath: fallback] }

    internal func resolveColor(_ color: Color?, fallback: KeyPath<ThemeUniforms, SIMD4<Float>>, opacity: CGFloat) -> SIMD4<Float> {
        let base = resolveColor(color, fallback: fallback)
        return SIMD4(base.x, base.y, base.z, base.w * Float(opacity))
    }
}
