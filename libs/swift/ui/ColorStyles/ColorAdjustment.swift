public import Color
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public enum ColorAdjustment<Source: Hashable & Sendable>: Hashable, Sendable {
    case mix(with: Source, ratio: Double, in: PerceptualColor.Interpolation = .oklab, premultiplied: Bool = true)
    case tint(over: Source, opacity: Double, increasedContrast: Double? = nil)
    case oklch(lightnessOffset: Double = 0, chromaScale: Double = 1, hueRotation: Double = 0, in: Gamut? = nil)
    case contrast(Contrast, against: Source, toward: Contrast.Direction? = nil)
    indirect case when(ColorScheme, contrast: ColorSchemeContrast? = nil, Self)
    case sequence([Self])

    public func applied(to color: PerceptualColor, scheme: ColorScheme, contrast: ColorSchemeContrast, resolving resolve: (Source) -> PerceptualColor) -> PerceptualColor {
        switch self {
        case .mix(let other, let ratio, let space, let premultiplied): color.mixed(with: resolve(other), ratio: ratio, in: space, premultiplied: premultiplied)
        case .tint(let ground, let opacity, let increased): color.withAlpha(contrast == .increased ? increased ?? opacity : opacity).composited(over: resolve(ground))
        case .oklch(let offset, let scale, let rotation, let gamut):
            color.adjusted(in: gamut) { channels in
                channels.lightness += offset
                channels.chroma *= scale
                channels.hue = channels.hue.map { hue in hue + rotation }
            }
        case .contrast(let minimum, let ground, let direction): color.withContrast(minimum.promoted(for: Contrast.Preference(contrast)), against: [resolve(ground)], toward: direction).color
        case .when(let appearance, let preference, let adjustment):
            scheme == appearance && (preference == nil || preference == contrast) ? adjustment.applied(to: color, scheme: scheme, contrast: contrast, resolving: resolve) : color
        case .sequence(let adjustments): adjustments.reduce(color) { result, adjustment in adjustment.applied(to: result, scheme: scheme, contrast: contrast, resolving: resolve) }
        }
    }
}

private struct AdjustedColor: ShapeStyle, Hashable {
    let base: SwiftUI.Color
    let adjustment: ColorAdjustment<SwiftUI.Color>

    func resolve(in environment: EnvironmentValues) -> SwiftUI.Color.ResolvedHDR {
        func color(_ source: SwiftUI.Color) -> PerceptualColor { PerceptualColor(resolved: source.resolvedHDR(in: environment)) }
        return adjustment.applied(to: color(base), scheme: environment.colorScheme, contrast: environment.colorSchemeContrast, resolving: color).resolved
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SwiftUI.Color { public func adjusted(_ adjustment: ColorAdjustment<Self>) -> Self { Self(AdjustedColor(base: self, adjustment: adjustment)) } }

extension ShapeStyle where Self: Hashable, Resolved == SwiftUI.Color.ResolvedHDR {
    public func adjusted(_ adjustment: ColorAdjustment<SwiftUI.Color>) -> SwiftUI.Color { SwiftUI.Color(self).adjusted(adjustment) }
}
