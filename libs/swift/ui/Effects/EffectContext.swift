internal import Algorithms
public import Color
internal import ColorUI
public import Containers
public import CoreGraphics
public import Imaging
public import Interface
internal import MemberwiseInit
@unsafe @preconcurrency internal import Metal
public import SwiftUI
internal import Synchronization
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

public struct EffectDriver: OptionSet, Hashable, Sendable {
    public static let clock = Self(rawValue: 1 << 0)
    public static let hover = Self(rawValue: 1 << 1)
    public static let drag = Self(rawValue: 1 << 2)

    public static let interactive: Self = [.clock, .hover, .drag]

    public let rawValue: UInt8

    public init(rawValue: UInt8) { self.rawValue = rawValue }

    func read(_ pointer: SurfaceInteraction) -> SurfaceInteraction { contains(pointer.isPressed || pointer.press > 0 ? .drag : .hover) ? pointer : .idle }
}

public struct EffectContext: Editable, Equatable, Sendable {
    struct ResolvedColor: Equatable, Sendable {
        static let clear = Self(sRGB: .zero)

        let sRGB: SIMD4<Float>
        let displayP3: SIMD4<Float>
        private let rec2020: SIMD4<Float>
        let headroom: Float?

        init(sRGB: SIMD4<Float>, headroom: Float? = nil) { self.init(sRGB, in: .sRGB, headroom: headroom) }
        init(displayP3: SIMD4<Float>) { self.init(displayP3, in: .displayP3) }
        init(_ color: Color.ResolvedHDR) { self.init(sRGB: color.linearRGBA, headroom: color.headroom) }

        init(_ color: PerceptualColor) {
            self.init(sRGB: color.linearRGBA(.sRGB), displayP3: color.linearRGBA(.displayP3), rec2020: color.linearRGBA(.rec2020), headroom: color.headroom.map(Float.init))
        }

        private init(sRGB: SIMD4<Float>, displayP3: SIMD4<Float>, rec2020: SIMD4<Float>, headroom: Float?) {
            (self.sRGB, self.displayP3, self.rec2020, self.headroom) = (sRGB, displayP3, rec2020, headroom)
        }

        private init(_ rgba: SIMD4<Float>, in source: Gamut, headroom: Float? = nil) {
            let rgb = SIMD3(Double(rgba.x), Double(rgba.y), Double(rgba.z))
            func light(_ target: Gamut) -> SIMD4<Float> { source == target ? rgba : SIMD4(SIMD3<Float>(source.convert(rgb, to: target)), rgba.w) }
            self.init(sRGB: light(.sRGB), displayP3: light(.displayP3), rec2020: light(.rec2020), headroom: headroom)
        }

        var color: Color { Color(Color.ResolvedHDR(linearRGBA: sRGB, headroom: headroom)) }

        var opaque: Self { withAlpha(1) }

        func mixed(with other: Self, share: Float) -> Self {
            switch share.unitClamped {
            case 0: return self
            case 1: return other
            case let part:
                let peak = headroom.map { left in max(left, other.headroom ?? left) } ?? other.headroom
                let weight = SIMD4(repeating: part)
                return Self(
                    sRGB: simd.mix(sRGB, other.sRGB, t: weight), displayP3: simd.mix(displayP3, other.displayP3, t: weight), rec2020: simd.mix(rec2020, other.rec2020, t: weight), headroom: peak)
            }
        }

        func faded(by opacity: Float) -> Self { withAlpha(sRGB.w * opacity.unitClamped) }

        func straight(in space: PixelColorSpace) -> SIMD4<Float> {
            switch space {
            case .extendedLinearSRGB: return sRGB
            case .extendedLinearDisplayP3: return displayP3
            case .extendedLinearBT2020: return rec2020
            case .sRGB, .extendedSRGB, .displayP3:
                let light = space.gamut == .sRGB ? sRGB : displayP3
                let rgb = SIMD3(Double(light.x), Double(light.y), Double(light.z))
                return SIMD4(SIMD3<Float>(space.gamut.encode(rgb)), light.w)
            }
        }

        func premultiplied(in space: PixelColorSpace) -> SIMD4<Float> {
            let light = straight(in: space)
            return light * SIMD4(light.w, light.w, light.w, 1)
        }

        private func withAlpha(_ alpha: Float) -> Self {
            func replacing(_ rgba: SIMD4<Float>) -> SIMD4<Float> { SIMD4(rgba.x, rgba.y, rgba.z, alpha) }
            return Self(sRGB: replacing(sRGB), displayP3: replacing(displayP3), rec2020: replacing(rec2020), headroom: headroom)
        }
    }

    private final class ThemeColors: Sendable, Equatable {
        let theme: ThemeUniforms
        private let resolved = Mutex(BoundedCache<SolvedColorScheme.Role, ResolvedColor>())

        init(_ theme: ThemeUniforms) { self.theme = theme }

        subscript(role: SolvedColorScheme.Role) -> ResolvedColor {
            resolved.value(forKey: role) { theme.overrides[role].map(ResolvedColor.init(displayP3:)) ?? ResolvedColor(theme.colors[role] ?? .clear) }
        }

        static func == (lhs: ThemeColors, rhs: ThemeColors) -> Bool { lhs === rhs || lhs.theme == rhs.theme }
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

    @TaskLocal private static var encodingColors: [Color: ResolvedColor] = [:]

    public var interaction: SurfaceInteraction
    public var time: Double
    public var loop: Double? = nil
    var overlap: Double? = nil
    var eye: ImageFrame.Eye?
    private var themeColors: ThemeColors
    public var reduceHighlightingEffects: Bool
    public var appearance: ResolvedAppearance
    public var isRTL: Bool
    public var destination: PixelColorSpace
    public var frameTiming: FrameTiming?
    public var headroom: Float
    public var lighting: LayerLighting?
    private(set) var stage: CGSize?
    public private(set) var colors: [SIMD4<Float>] = []
    private var resolvedColors: [Color: ResolvedColor]?

    public init(
        interaction: SurfaceInteraction = .idle, time: Double = 0, theme: ThemeUniforms? = nil, colorScheme: ColorScheme = .dark, contrast: ColorSchemeContrast = .standard, pixelLength: CGFloat = 1,
        reduceTransparency: Bool = false, isRTL: Bool = false, destination: PixelColorSpace = .extendedLinearDisplayP3, frameTiming: FrameTiming? = nil, headroom: Float = 1,
        lighting: LayerLighting? = nil, reduceHighlightingEffects: Bool = false
    ) {
        self.init(
            appearance: ResolvedAppearance(colorScheme: colorScheme, contrast: contrast, displayScale: 1 / pixelLength, reduceTransparency: reduceTransparency), interaction: interaction, time: time,
            theme: theme, isRTL: isRTL, destination: destination, frameTiming: frameTiming, headroom: headroom, lighting: lighting, reduceHighlightingEffects: reduceHighlightingEffects)
    }

    public init(
        appearance: ResolvedAppearance, interaction: SurfaceInteraction = .idle, time: Double = 0, theme: ThemeUniforms? = nil, isRTL: Bool = false,
        destination: PixelColorSpace = .extendedLinearDisplayP3, frameTiming: FrameTiming? = nil, headroom: Float = 1, lighting: LayerLighting? = nil, reduceHighlightingEffects: Bool = false
    ) {
        (self.interaction, self.time, self.appearance) = (interaction, time, appearance)
        themeColors = ThemeColors(theme ?? Theme().uniforms(in: appearance.environmentValues))
        self.reduceHighlightingEffects = reduceHighlightingEffects
        (self.isRTL, self.destination, self.frameTiming, self.headroom, self.lighting) = (isRTL, destination, frameTiming, headroom, lighting)
    }

    @MainActor public init(environment: EnvironmentValues, interaction: SurfaceInteraction? = nil, time: Double = 0, colors: [EffectColor] = []) {
        self.init(resolving: environment, colors: colors, interaction: interaction ?? environment.surfaceInteractionChannel?.current ?? .idle, time: time)
    }

    init(resolving environment: EnvironmentValues, colors: [EffectColor] = [], authoredColors: [EffectColor] = [], interaction: SurfaceInteraction = .idle, time: Double = 0) {
        let lighting = environment.sceneLighting?.lighting
        self.init(
            appearance: environment.resolvedAppearance, interaction: interaction, time: time, theme: environment.theme.uniforms(in: environment), isRTL: environment.layoutDirection == .rightToLeft,
            lighting: lighting, reduceHighlightingEffects: environment.accessibilityReduceHighlightingEffects)
        stage = environment.sceneLighting?.size
        resolvedColors = Self.samples(in: [colors, authoredColors, lighting?.colors ?? []].joined()) { paint in ResolvedColor(paint.resolvedHDR(in: environment)) }
        self.colors = colors.map { color in color.displayP3(in: self) }
    }

    public var theme: ThemeUniforms {
        get { themeColors.theme }
        set { themeColors = ThemeColors(newValue) }
    }

    public var pixelLength: CGFloat {
        get { appearance.pixelLength }
        set { appearance.displayScale = 1 / newValue }
    }

    public var colorScheme: ColorScheme { appearance.colorScheme }
    public var contrast: ColorSchemeContrast { appearance.contrast }
    public var reduceTransparency: Bool { appearance.reduceTransparency }

    var content: Self { with { still in (still.interaction, still.time, still.frameTiming, still.headroom) = (.idle, 0, nil, 1) } }
    var still: Self { with { still in (still.time, still.frameTiming) = (0, nil) } }

    public func isContentEqual(to other: Self) -> Bool { content == other.content }

    func size(of texture: any MTLTexture) -> CGSize { CGSize(width: CGFloat(texture.width) * pixelLength, height: CGFloat(texture.height) * pixelLength) }

    func read(by drivers: EffectDriver) -> Self {
        with { read in
            read.time = drivers.contains(.clock) ? time : 0
            read.interaction = drivers.read(interaction)
            read.frameTiming = nil
        }
    }

    // --- [TIME]

    private var repeated: Double? { loop.flatMap { $0.isFinite && $0 > 0 ? $0 : nil } }
    private var moment: Double { time - (overlap ?? 0) }

    public func looped(_ time: Double) -> Double {
        let shown = time - (overlap ?? 0)
        return repeated.map { seconds in
            let turn = EffectClock.periods(through: shown, every: seconds)
            let offset = abs(turn) < 2 / Double.ulpOfOne ? shown - seconds * turn : shown.truncatingRemainder(dividingBy: seconds)
            return min(offset < 0 ? offset + seconds : offset, seconds.nextDown)
        } ?? shown
    }

    public func paced(_ perSecond: Double) -> Double { repeated.map { seconds in (perSecond * seconds).rounded() / seconds } ?? perSecond }

    public func period(_ rate: Double) -> UInt32 { Self.wrapped(EffectClock.periods(through: moment, at: max(0, rate)), every: round(of: rate)) ?? 0 }

    static func wrapped(_ count: Double, every interval: UInt32? = nil) -> UInt32? {
        let whole = interval.map(Double.init) ?? (Double(UInt32.max) + 1)
        let position = count.truncatingRemainder(dividingBy: whole)
        return UInt32(exactly: position < 0 ? position + whole : position)
    }

    func looped(_ step: SimulationStep) -> SimulationStep { SimulationStep(index: step.index, time: looped(step.time - step.seconds) + step.seconds, seconds: step.seconds) }
    func cycle(_ perSecond: Double, offset: Double = 0) -> Double { simd_fract(moment * paced(perSecond) + offset) }
    func round(of rate: Double) -> UInt32? { repeated.flatMap { seconds in UInt32(exactly: max(1, (seconds * max(0, rate)).rounded())) } }

    // --- [COLORS]

    var decorativeInteraction: SurfaceInteraction { reduceHighlightingEffects ? .idle : interaction }
    var luminance: SIMD3<Float> { destination.gamut.luminanceWeights }

    public func perceived(_ color: EffectColor) -> PerceptualColor {
        let sample = color.resolved(in: self)
        let rgba = sample.sRGB
        return PerceptualColor(gamut: .sRGB, linear: SIMD3<Double>(SIMD3(rgba.x, rgba.y, rgba.z)), alpha: Double(rgba.w), headroom: sample.headroom.map(Double.init))
    }

    public func themeColor(_ role: SolvedColorScheme.Role) -> Color { themeColors[role].color }

    public func withEncodingColors<Value, Failure: Error>(_ encode: () throws(Failure) -> Value) throws(Failure) -> Value {
        try Self.$encodingColors.withValue(resolvedColors ?? [:]) { Result(catching: encode) }.get()
    }

    mutating func resolve(_ colors: @autoclosure () -> [EffectColor], in environment: EnvironmentValues?) {
        resolvedColors =
            environment.map { environment in Self.samples(in: colors(), startingWith: resolvedColors ?? [:]) { paint in ResolvedColor(paint.resolvedHDR(in: environment)) } } ?? resolvedColors
    }

    func restricted(to colors: @autoclosure () -> [EffectColor]) -> Self {
        if let resolvedColors, !resolvedColors.isEmpty {
            with { context in context.resolvedColors = Self.samples(in: [colors(), lighting?.colors ?? []].joined()) { resolvedColors[$0] } }
        } else {
            self
        }
    }

    func resolved(_ color: Color) -> ResolvedColor {
        switch resolvedColors {
        case let samples?: samples[color] ?? .clear
        case nil: ResolvedColor(color.resolvedHDR(in: appearance.environmentValues))
        }
    }

    func resolved(_ role: SolvedColorScheme.Role) -> ResolvedColor { themeColors[role] }
    func working(for picture: any MTLTexture) -> PixelColorSpace { destination.stored(in: picture.pixelFormat).linear }
    func straight(_ color: EffectColor, in space: PixelColorSpace) -> SIMD4<Float> { color.resolved(in: self).straight(in: space) }
    func light(_ color: EffectColor, in space: PixelColorSpace) -> SIMD4<Float> { color.resolved(in: self).premultiplied(in: space) }
    func luminance(of picture: any MTLTexture) -> SIMD3<Float> { working(for: picture).gamut.luminanceWeights }
    static func captured(_ color: Color) -> ResolvedColor? { encodingColors[color] ?? color.cgColor.flatMap(PerceptualColor.init(cgColor:)).map(ResolvedColor.init) }

    private static func samples(in roots: some Sequence<EffectColor>, startingWith entries: [Color: ResolvedColor] = [:], using sample: (Color) -> ResolvedColor?) -> [Color: ResolvedColor] {
        let paints = sequence(state: roots.reversed()) { pending in
            pending.popLast().map { color -> Color? in
                switch color {
                case .stated(let paint): return paint
                case .mixed(let first, let second, _):
                    pending.append(second)
                    pending.append(first)
                case .faded(let base, _): pending.append(base)
                case .light, .theme: break
                }
                return nil
            }
        }
        let fresh: [(Color, ResolvedColor)] = paints.lazy.compacted().uniqued().compactMap { paint in entries[paint] == nil ? sample(paint).map { (paint, $0) } : nil }
        return entries.merging(fresh) { first, _ in first }
    }
}
