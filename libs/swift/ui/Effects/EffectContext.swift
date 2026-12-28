public import Color
internal import ColorUI
public import CoreGraphics
public import Imaging
public import Interface
internal import MemberwiseInit
@unsafe @preconcurrency internal import Metal
public import Rendering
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

public struct EffectContext: Editable, Equatable, Sendable {
    internal struct ResolvedColor: Equatable, Sendable {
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
    internal var overlap: Double? = nil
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

    @MainActor public init(environment: EnvironmentValues, interaction: SurfaceInteraction? = nil, time: Double = 0, colors: [EffectColor] = []) {
        self.init(resolving: environment, colors: colors, interaction: interaction ?? environment.surfaceInteractionChannel?.current ?? .idle, time: time)
    }

    internal init(resolving environment: EnvironmentValues, colors: [EffectColor] = [], authoredColors: [EffectColor] = [], interaction: SurfaceInteraction = .idle, time: Double = 0) {
        let lighting = environment.sceneLighting?.lighting
        self.init(
            appearance: environment.resolvedAppearance, interaction: interaction, time: time, theme: environment.theme.uniforms(in: environment), isRTL: environment.layoutDirection == .rightToLeft,
            lighting: lighting)
        let asked: [EffectColor] = [colors, authoredColors, lighting?.colors ?? []].flatMap(\.self)
        let stated = Set(asked.flatMap(\.stated))
        resolvedColors = Dictionary(uniqueKeysWithValues: stated.lazy.map { color in (color, ResolvedColor(color.resolvedHDR(in: environment))) })
        let context = self
        self.colors = colors.map { color in color.displayP3(in: context) }
    }

    public var pixelLength: CGFloat {
        get { appearance.pixelLength }
        set { appearance.displayScale = 1 / newValue }
    }
    public var colorScheme: ColorScheme { appearance.colorScheme }
    public var contrast: ColorSchemeContrast { appearance.contrast }
    public var reduceTransparency: Bool { appearance.reduceTransparency }

    internal func size(of texture: any MTLTexture) -> CGSize { CGSize(width: CGFloat(texture.width) * pixelLength, height: CGFloat(texture.height) * pixelLength) }

    internal var content: Self { with { still in (still.interaction, still.time, still.frameTiming, still.headroom) = (.idle, 0, nil, 1) } }

    internal var still: Self { with { still in (still.time, still.frameTiming) = (0, nil) } }

    public func isContentEqual(to other: Self) -> Bool { content == other.content }

    // --- [TIME]

    private var repeated: Double? { loop.flatMap { seconds in seconds > 0 ? seconds : nil } }

    private var moment: Double { time - (overlap ?? 0) }

    public func looped(_ time: Double) -> Double {
        let shown = time - (overlap ?? 0)
        return repeated.map { seconds in max(0, shown - seconds * (shown / seconds + 1e-6).rounded(.down)) } ?? shown
    }

    internal func looped(_ step: SimulationStep) -> SimulationStep { SimulationStep(index: step.index, time: looped(step.time - step.seconds) + step.seconds, seconds: step.seconds) }

    public func paced(_ perSecond: Double) -> Double { repeated.map { seconds in (perSecond * seconds).rounded() / seconds } ?? perSecond }

    internal func cycle(_ perSecond: Double, offset: Double = 0) -> Double {
        let turns = moment * paced(perSecond) + offset
        return turns - turns.rounded(.down)
    }

    internal func round(of rate: Double) -> UInt32? { repeated.flatMap { seconds in UInt32(exactly: max(1, (seconds * max(0, rate)).rounded())) } }

    public func period(_ rate: Double) -> UInt32 {
        let whole = round(of: rate).map(Double.init) ?? Double(UInt64(UInt32.max) + 1)
        let count = (moment * max(0, rate) + 1e-6).rounded(.down)
        return UInt32(exactly: count - whole * (count / whole).rounded(.down)) ?? 0
    }

    // --- [COLORS]

    internal func resolved(_ color: Color) -> ResolvedColor { resolvedColors[color] ?? ResolvedColor(color.resolvedHDR(in: appearance.environmentValues)) }

    public func perceived(_ color: EffectColor) -> PerceptualColor {
        let light = color.sRGB(in: self)
        return PerceptualColor(gamut: .sRGB, linear: SIMD3<Double>(SIMD3(light.x, light.y, light.z)), alpha: Double(light.w))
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
