public import Appearance
public import CoreGraphics
public import Motion
internal import ShaderLayout
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct EffectDriver: OptionSet, Hashable, Sendable {
    public let rawValue: UInt8

    public init(rawValue: UInt8) {
        self.rawValue = rawValue
    }

    public static let clock = Self(rawValue: 1 << 0)
    public static let hover = Self(rawValue: 1 << 1)
    public static let drag = Self(rawValue: 1 << 2)

    public static let interactive: Self = [.clock, .hover, .drag]
}

// --- [MODELS] --------------------------------------------------------------------------

extension ThemeUniforms {
    internal var abiUniforms: rasm_theme_uniforms {
        rasm_theme_uniforms(
            canvas: canvas,
            surface: surface,
            panel: panel,
            overlay: overlay,
            primary_ink: primaryInk,
            secondary_ink: secondaryInk,
            muted_ink: mutedInk,
            border: border,
            border_subtle: borderSubtle,
            accent: accent,
            selection: selection,
            scrim: scrim,
            shadow: shadow,
            corner_radius: cornerRadius,
            hairline_width: hairlineWidth,
            contrast_scale: contrastScale,
            pixel_scale: pixelScale,
        )
    }
}

public struct EffectContext: Equatable, Sendable {
    public static let idle = Self()

    public let interaction: SurfaceInteraction
    public let time: Double
    public let theme: ThemeUniforms
    public let colorScheme: ColorScheme
    public let contrast: ColorSchemeContrast
    public let pixelLength: CGFloat
    public let reduceTransparency: Bool
    public let isRTL: Bool

    public init(
        interaction: SurfaceInteraction = .idle,
        time: Double = 0,
        theme: ThemeUniforms = Theme.default.uniforms(colorScheme: .dark),
        colorScheme: ColorScheme = .dark,
        contrast: ColorSchemeContrast = .standard,
        pixelLength: CGFloat = 0.5,
        reduceTransparency: Bool = false,
        isRTL: Bool = false,
    ) {
        self.interaction = interaction
        self.time = time.isFinite ? time : 0
        self.theme = theme
        self.colorScheme = colorScheme
        self.contrast = contrast
        self.pixelLength = pixelLength.isFinite && pixelLength > 0 ? pixelLength : 0.5
        self.reduceTransparency = reduceTransparency
        self.isRTL = isRTL
    }

    @MainActor
    internal init(
        environment: EnvironmentValues,
        interaction: SurfaceInteraction? = nil,
        time: Double = 0,
    ) {
        self.init(
            interaction: interaction ?? environment.surfaceInteractionChannel?.current ?? .idle,
            time: time,
            theme: environment.theme.uniforms(
                colorScheme: environment.colorScheme,
                contrast: environment.colorSchemeContrast,
                pixelLength: environment.pixelLength,
            ),
            colorScheme: environment.colorScheme,
            contrast: environment.colorSchemeContrast,
            pixelLength: environment.pixelLength,
            reduceTransparency: environment.accessibilityReduceTransparency,
            isRTL: environment.layoutDirection == .rightToLeft,
        )
    }

    internal var abiUniforms: rasm_theme_uniforms {
        theme.abiUniforms
    }

    internal func withTime(_ newTime: Double) -> Self {
        Self(
            interaction: interaction,
            time: newTime,
            theme: theme,
            colorScheme: colorScheme,
            contrast: contrast,
            pixelLength: pixelLength,
            reduceTransparency: reduceTransparency,
            isRTL: isRTL,
        )
    }

    internal func resolveRGBA(_ color: Color) -> SIMD4<Float> {
        let resolved = color.resolve(in: resolutionEnvironment)
        return SIMD4(resolved.linearRed, resolved.linearGreen, resolved.linearBlue, resolved.opacity)
    }

    internal func resolveColor(_ color: Color?, fallback: KeyPath<ThemeUniforms, SIMD4<Float>>) -> SIMD4<Float> {
        color.map(resolveRGBA) ?? theme[keyPath: fallback]
    }

    internal func resolveColor(_ color: Color?, fallback: KeyPath<ThemeUniforms, SIMD4<Float>>, opacity: CGFloat) -> SIMD4<Float> {
        let base = resolveColor(color, fallback: fallback)
        return SIMD4(base.x, base.y, base.z, base.w * Float(opacity))
    }

    private var resolutionEnvironment: EnvironmentValues {
        var env = EnvironmentValues()
        env.colorScheme = colorScheme
        return env
    }
}
