public import Color
internal import ColorUI
public import CoreGraphics
public import Imaging
public import Interface
internal import MemberwiseInit
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import ShadingLayout
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct EffectDriver: OptionSet, Hashable, Sendable {
    public static let clock = Self(rawValue: 1 << 0)
    public static let hover = Self(rawValue: 1 << 1)
    public static let drag = Self(rawValue: 1 << 2)

    public static let interactive: Self = [.clock, .hover, .drag]

    public let rawValue: UInt8

    public init(rawValue: UInt8) { self.rawValue = rawValue }
}

public struct EffectContext: Equatable, Sendable {
    private struct ResolvedColor: Equatable, Sendable {
        let sRGB: SIMD4<Float>
        let displayP3: SIMD4<Float>

        init(_ color: Color.ResolvedHDR) {
            sRGB = color.linearRGBA
            let rgb = SIMD3(Double(color.linearRed), Double(color.linearGreen), Double(color.linearBlue))
            displayP3 = SIMD4(SIMD3<Float>(Gamut.sRGB.convert(rgb, to: .displayP3)), color.opacity)
        }
    }

    @MemberwiseInit(.public) public struct FrameTiming: Equatable, Sendable {
        public var presentationTimestamp: Double
        public var submissionDeadline: Double? = nil
        public var elapsed: Double = 0
        public var nominalInterval: Double? = nil

        public var gpuBudget: Double? { submissionDeadline.flatMap { deadline in presentationTimestamp > deadline ? presentationTimestamp - deadline : nil } }

        public func remainingUntilDeadline(at timestamp: Double) -> Double? { submissionDeadline.map { deadline in max(0, deadline - timestamp) } }
    }

    public static let idle = Self()
    private static let linearDisplayP3 = PixelColorSpace.extendedLinearDisplayP3.cgColorSpace

    public var interaction: SurfaceInteraction
    public var time: Double
    public var loop: Double? = nil
    public var theme: ThemeUniforms
    public var appearance: ResolvedAppearance
    public var isRTL: Bool
    public var destination: PixelColorSpace
    public var frameTiming: FrameTiming?
    public var headroom: Float
    public var lighting: LayerLighting?
    public private(set) var colors: [SIMD4<Float>] = []
    private var resolvedColors: [Color: ResolvedColor] = [:]

    public init(
        interaction: SurfaceInteraction = .idle, time: Double = 0, theme: ThemeUniforms? = nil, colorScheme: ColorScheme = .dark, contrast: ColorSchemeContrast = .standard, pixelLength: CGFloat = 1,
        reduceTransparency: Bool = false, isRTL: Bool = false, destination: PixelColorSpace = .extendedLinearDisplayP3, frameTiming: FrameTiming? = nil, headroom: Float = 1,
        lighting: LayerLighting? = nil
    ) {
        self.init(
            appearance: ResolvedAppearance(colorScheme: colorScheme, contrast: contrast, displayScale: 1 / pixelLength, reduceTransparency: reduceTransparency), interaction: interaction, time: time,
            theme: theme, isRTL: isRTL, destination: destination, frameTiming: frameTiming, headroom: headroom, lighting: lighting)
    }

    public init(
        appearance: ResolvedAppearance, interaction: SurfaceInteraction = .idle, time: Double = 0, theme: ThemeUniforms? = nil, isRTL: Bool = false,
        destination: PixelColorSpace = .extendedLinearDisplayP3, frameTiming: FrameTiming? = nil, headroom: Float = 1, lighting: LayerLighting? = nil
    ) {
        (self.interaction, self.time, self.theme, self.appearance) = (interaction, time, theme ?? Theme.default.uniforms(in: appearance.environmentValues), appearance)
        (self.isRTL, self.destination, self.frameTiming, self.headroom, self.lighting) = (isRTL, destination, frameTiming, headroom, lighting)
    }

    @MainActor public init(environment: EnvironmentValues, interaction: SurfaceInteraction? = nil, time: Double = 0, colors: [Color] = []) {
        self.init(resolving: environment, colors: colors, interaction: interaction ?? environment.surfaceInteractionChannel?.current ?? .idle, time: time)
    }

    internal init(resolving environment: EnvironmentValues, colors: [Color] = [], authoredColors: Set<Color> = [], interaction: SurfaceInteraction = .idle, time: Double = 0) {
        let lighting = environment.sceneLighting?.lighting
        let resolved = { (color: Color) in ResolvedColor(color.resolvedHDR(in: environment)) }
        self.init(
            appearance: environment.resolvedAppearance, interaction: interaction, time: time, theme: environment.theme.uniforms(in: environment), isRTL: environment.layoutDirection == .rightToLeft,
            lighting: lighting)
        resolvedColors = Dictionary(uniqueKeysWithValues: authoredColors.union(lighting?.colors ?? []).lazy.map { color in (color, resolved(color)) })
        self.colors = colors.map { [resolvedColors] color in (resolvedColors[color] ?? resolved(color)).displayP3 }
    }

    public var pixelLength: CGFloat {
        get { appearance.pixelLength }
        set { appearance.displayScale = 1 / newValue }
    }
    public var colorScheme: ColorScheme { appearance.colorScheme }
    public var contrast: ColorSchemeContrast { appearance.contrast }
    public var reduceTransparency: Bool { appearance.reduceTransparency }

    public func with(_ edit: (inout Self) -> Void) -> Self {
        var copy = self
        edit(&copy)
        return copy
    }

    internal func size(of texture: any MTLTexture) -> CGSize { CGSize(width: CGFloat(texture.width) * pixelLength, height: CGFloat(texture.height) * pixelLength) }

    internal var content: Self { with { still in (still.interaction, still.time, still.frameTiming, still.headroom) = (.idle, 0, nil, 1) } }

    public func isContentEqual(to other: Self) -> Bool { content == other.content }

    // --- [TIME]

    private var repeated: Double? { loop.flatMap { seconds in seconds > 0 ? seconds : nil } }

    public func looped(_ time: Double) -> Double { repeated.map { seconds in max(0, time - seconds * (time / seconds + 1e-6).rounded(.down)) } ?? time }

    public func paced(_ perSecond: Double) -> Double { repeated.map { seconds in (perSecond * seconds).rounded() / seconds } ?? perSecond }

    internal func cycle(_ perSecond: Double, offset: Double = 0) -> Double {
        let turns = time * paced(perSecond) + offset
        return turns - turns.rounded(.down)
    }

    public func period(_ rate: Double) -> UInt32 {
        let whole = repeated.map { seconds in max(1, (seconds * max(0, rate)).rounded()) } ?? Double(UInt64(UInt32.max) + 1)
        let count = (time * max(0, rate) + 1e-6).rounded(.down)
        return UInt32(exactly: count - whole * (count / whole).rounded(.down)) ?? 0
    }

    // --- [COLORS]

    internal func resolveLinearSRGB(_ color: Color) -> SIMD4<Float> { resolvedColors[color]?.sRGB ?? color.resolvedHDR(in: appearance.environmentValues).linearRGBA }

    public func perceived(_ color: Color) -> PerceptualColor {
        let light = resolveLinearSRGB(color)
        return PerceptualColor(gamut: .sRGB, linear: SIMD3<Double>(SIMD3(light.x, light.y, light.z)), alpha: Double(light.w))
    }

    public func resolveRGBA(_ color: Color) -> SIMD4<Float> { resolvedColors[color]?.displayP3 ?? ResolvedColor(color.resolvedHDR(in: appearance.environmentValues)).displayP3 }

    internal func resolveColor(_ color: Color?, fallback: KeyPath<ThemeUniforms, SIMD4<Float>>) -> SIMD4<Float> { color.map(resolveRGBA) ?? theme[keyPath: fallback] }

    internal func resolveColor(_ color: Color?, fallback: KeyPath<ThemeUniforms, SIMD4<Float>>, opacity: CGFloat) -> SIMD4<Float> {
        let base = resolveColor(color, fallback: fallback)
        return SIMD4(base.x, base.y, base.z, base.w * Float(opacity))
    }

    public func themeColor(_ token: KeyPath<ThemeUniforms, SIMD4<Float>>) -> Color { Self.color(inLinearDisplayP3: theme[keyPath: token]) }

    internal static func color(inLinearDisplayP3 rgba: SIMD4<Float>) -> Color { cgColor(rgba, in: linearDisplayP3).map(Color.init(cgColor:)) ?? .clear }

    private static func cgColor(_ rgba: SIMD4<Float>, in space: CGColorSpace?) -> CGColor? {
        let components = [CGFloat(rgba.x), CGFloat(rgba.y), CGFloat(rgba.z), CGFloat(rgba.w)]
        return space.flatMap { unsafe CGColor(colorSpace: $0, components: components) }
    }

    internal static func convertLinearDisplayP3(_ rgba: SIMD4<Float>, to destination: PixelColorSpace) -> SIMD4<Float> {
        let gamut = destination.gamut
        let input = SIMD3(Double(rgba.x), Double(rgba.y), Double(rgba.z))
        let linear = Gamut.displayP3.convert(input, to: gamut)
        let output = destination == destination.linear ? linear : gamut.encode(linear)
        return SIMD4(SIMD3<Float>(output), rgba.w)
    }
}

extension Color.ResolvedHDR { fileprivate var linearRGBA: SIMD4<Float> { SIMD4(linearRed, linearGreen, linearBlue, opacity) } }
