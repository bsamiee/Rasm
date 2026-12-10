public import Appearance
public import CoreGraphics
public import Motion
internal import ShaderABI
public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

public struct EffectTheme: Equatable, Hashable, Sendable {
    public static let `default` = Self(uniforms: Theme.default.uniforms(colorScheme: .dark))

    public let canvas: SIMD4<Float>
    public let surface: SIMD4<Float>
    public let panel: SIMD4<Float>
    public let overlay: SIMD4<Float>
    public let primaryInk: SIMD4<Float>
    public let secondaryInk: SIMD4<Float>
    public let mutedInk: SIMD4<Float>
    public let border: SIMD4<Float>
    public let borderSubtle: SIMD4<Float>
    public let accent: SIMD4<Float>
    public let selection: SIMD4<Float>
    public let scrim: SIMD4<Float>
    public let shadow: SIMD4<Float>
    public let cornerRadius: Float
    public let hairlineWidth: Float
    public let contrastScale: Float
    public let pixelScale: Float

    public init(uniforms: ThemeUniforms) {
        self.canvas = uniforms.canvas
        self.surface = uniforms.surface
        self.panel = uniforms.panel
        self.overlay = uniforms.overlay
        self.primaryInk = uniforms.primaryInk
        self.secondaryInk = uniforms.secondaryInk
        self.mutedInk = uniforms.mutedInk
        self.border = uniforms.border
        self.borderSubtle = uniforms.borderSubtle
        self.accent = uniforms.accent
        self.selection = uniforms.selection
        self.scrim = uniforms.scrim
        self.shadow = uniforms.shadow
        self.cornerRadius = uniforms.cornerRadius
        self.hairlineWidth = uniforms.hairlineWidth
        self.contrastScale = uniforms.contrastScale
        self.pixelScale = uniforms.pixelScale
    }

    public init(
        theme: Theme,
        colorScheme: ColorScheme,
        contrast: ColorSchemeContrast = .standard,
        pixelLength: CGFloat = 0.5,
    ) {
        self.init(uniforms: theme.uniforms(colorScheme: colorScheme, contrast: contrast, pixelLength: pixelLength))
    }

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
    public let theme: EffectTheme
    public let colorScheme: ColorScheme
    public let contrast: ColorSchemeContrast
    public let pixelLength: CGFloat
    public let reduceTransparency: Bool
    public let isRTL: Bool

    public init(
        interaction: SurfaceInteraction = .idle,
        time: Double = 0,
        theme: EffectTheme = .default,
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

    internal var abiUniforms: rasm_theme_uniforms {
        theme.abiUniforms
    }

    internal func resolveRGBA(_ color: Color) -> SIMD4<Float> {
        let resolved = color.resolve(in: resolutionEnvironment)
        return SIMD4(resolved.linearRed, resolved.linearGreen, resolved.linearBlue, resolved.opacity)
    }

    private var resolutionEnvironment: EnvironmentValues {
        var env = EnvironmentValues()
        env.colorScheme = colorScheme
        return env
    }
}
