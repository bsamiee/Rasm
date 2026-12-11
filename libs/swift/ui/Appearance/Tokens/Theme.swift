internal import Color
public import Motion
public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

public struct ThemeUniforms: Equatable, Hashable, Sendable, BitwiseCopyable {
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

    public init(
        canvas: SIMD4<Float>,
        surface: SIMD4<Float>,
        panel: SIMD4<Float>,
        overlay: SIMD4<Float>,
        primaryInk: SIMD4<Float>,
        secondaryInk: SIMD4<Float>,
        mutedInk: SIMD4<Float>,
        border: SIMD4<Float>,
        borderSubtle: SIMD4<Float>,
        accent: SIMD4<Float>,
        selection: SIMD4<Float>,
        scrim: SIMD4<Float>,
        shadow: SIMD4<Float>,
        cornerRadius: Float,
        hairlineWidth: Float,
        contrastScale: Float,
        pixelScale: Float,
    ) {
        self.canvas = canvas
        self.surface = surface
        self.panel = panel
        self.overlay = overlay
        self.primaryInk = primaryInk
        self.secondaryInk = secondaryInk
        self.mutedInk = mutedInk
        self.border = border
        self.borderSubtle = borderSubtle
        self.accent = accent
        self.selection = selection
        self.scrim = scrim
        self.shadow = shadow
        self.cornerRadius = cornerRadius
        self.hairlineWidth = hairlineWidth
        self.contrastScale = contrastScale
        self.pixelScale = pixelScale
    }
}

public struct Theme: Equatable, Hashable, Sendable {
    // --- [PRESETS]

    public static let `default` = Self()

    // --- [NAMESPACES]

    public var colors: Palette
    public var typography: Typography
    public var spacing: SpacingScale
    public var radii: CornerRadii
    public var elevation: Elevation
    public var motion: MotionScale
    public var surface: SurfaceConfiguration

    public init(
        colors: Palette = .default,
        typography: Typography = Typography(),
        spacing: SpacingScale = .regular,
        radii: CornerRadii = .regular,
        elevation: Elevation = .standard,
        motion: MotionScale = .standard,
        surface: SurfaceConfiguration = .default,
    ) {
        self.colors = colors
        self.typography = typography
        self.spacing = spacing
        self.radii = radii
        self.elevation = elevation
        self.motion = motion
        self.surface = surface
    }

    public var surfaceShape: ConcentricRectangle {
        surface.usesConcentricCorners
            ? radii.concentricShape()
            : radii.concentricShape(tier: .panel)
    }

    public func uniforms(
        colorScheme: ColorScheme,
        contrast: ColorSchemeContrast = .standard,
        pixelLength: CGFloat = 0.5,
    ) -> ThemeUniforms {
        let resolved = colors.resolved(for: colorScheme, contrast: contrast)
        let validPixelLength = pixelLength.isFinite && pixelLength > 0 ? pixelLength : 1.0
        return ThemeUniforms(
            canvas: resolved[.canvas].linearDisplayP3SIMD4,
            surface: resolved[.surface].linearDisplayP3SIMD4,
            panel: resolved[.panel].linearDisplayP3SIMD4,
            overlay: resolved[.overlay].linearDisplayP3SIMD4,
            primaryInk: resolved[.primary].linearDisplayP3SIMD4,
            secondaryInk: resolved[.secondary].linearDisplayP3SIMD4,
            mutedInk: resolved[.muted].linearDisplayP3SIMD4,
            border: resolved[.border].linearDisplayP3SIMD4,
            borderSubtle: resolved[.borderSubtle].linearDisplayP3SIMD4,
            accent: resolved[.accent].linearDisplayP3SIMD4,
            selection: resolved[.selection].linearDisplayP3SIMD4,
            scrim: resolved[.scrim].linearDisplayP3SIMD4,
            shadow: resolved[.shadow].linearDisplayP3SIMD4,
            cornerRadius: Float(radii.panel),
            hairlineWidth: Float(hairlineStrokeWidth(pixelLength: validPixelLength, contrast: contrast)),
            contrastScale: contrast == .increased ? 1.5 : 1.0,
            pixelScale: Float(1.0 / validPixelLength),
        )
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

extension EnvironmentValues {
    @Entry public var theme: Theme = .default
}

extension View {
    public func theme(_ theme: Theme) -> some View {
        transformEnvironment(\.theme) { inherited in
            var scoped = theme
            scoped.colors.accentOverride = theme.colors.accentOverride ?? inherited.colors.accentOverride
            inherited = scoped
        }
        .environment(\.motionScale, theme.motion)
    }
}
