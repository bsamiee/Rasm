public import Color
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public enum ColorAdjustment<Source: Hashable & Sendable>: Hashable, Sendable {
    public enum Use: Sendable { case paint, support }

    case mix(with: Source, ratio: Double, in: PerceptualColor.Interpolation = .oklab, premultiplied: Bool = true)
    case tint(over: Source, opacity: Double, increasedContrast: Double? = nil)
    case oklch(lightnessOffset: Double = 0, chromaScale: Double = 1, hueRotation: Double = 0, in: Gamut? = nil)
    case contrast(Contrast, against: Source, in: Gamut? = nil, toward: Contrast.Direction? = nil, backing: Source? = nil)
    indirect case when(ColorScheme, contrast: ColorSchemeContrast? = nil, Self)
    case sequence([Self])

    public func applied(
        to color: PerceptualColor, scheme: ColorScheme, contrast: ColorSchemeContrast, view: @escaping (PerceptualColor) -> PerceptualColor = \.self,
        promoting promote: ((Contrast) -> Contrast)? = nil, resolving resolve: (Source, Use) -> PerceptualColor
    ) -> PerceptualColor {
        func apply(_ color: PerceptualColor, _ adjustment: Self) -> PerceptualColor {
            switch adjustment {
            case .mix(let other, let ratio, let space, let premultiplied): color.mixed(with: resolve(other, .paint), ratio: ratio, in: space, premultiplied: premultiplied)
            case .tint(let ground, let opacity, let increased): color.withAlpha(contrast == .increased ? increased ?? opacity : opacity).composited(over: resolve(ground, .paint))
            case .oklch(let offset, let scale, let rotation, let gamut):
                color.adjusted(in: gamut) { channels in
                    channels.lightness += offset
                    channels.chroma *= scale
                    channels.hue = channels.hue.map { hue in hue + rotation }
                }
            case .contrast(let minimum, let ground, let gamut, let direction, let backing):
                color.withContrast(
                    promote?(minimum) ?? minimum.promoted(for: Contrast.Preference(contrast)), against: [resolve(ground, backing == nil ? .support : .paint)], in: gamut, toward: direction,
                    backing: backing.map { source in resolve(source, .support) }, view: view
                ).color
            case .when(let appearance, let preference, let adjustment): scheme == appearance && (preference == nil || preference == contrast) ? apply(color, adjustment) : color
            case .sequence(let adjustments): adjustments.reduce(color, apply)
            }
        }
        return apply(color, self)
    }
}

private struct AdjustedColor: ShapeStyle, Hashable {
    let base: SwiftUI.Color
    let adjustment: ColorAdjustment<SwiftUI.Color>

    func resolve(in environment: EnvironmentValues) -> SwiftUI.Color.ResolvedHDR {
        func color(_ source: SwiftUI.Color) -> PerceptualColor { PerceptualColor(resolved: source.resolvedHDR(in: environment)) }
        return adjustment.applied(to: color(base), scheme: environment.colorScheme, contrast: environment.colorSchemeContrast) { source, _ in color(source) }.resolved
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SwiftUI.Color { public func adjusted(_ adjustment: ColorAdjustment<Self>) -> Self { Self(AdjustedColor(base: self, adjustment: adjustment)) } }

extension ShapeStyle where Self: Hashable, Resolved == SwiftUI.Color.ResolvedHDR {
    public func adjusted(_ adjustment: ColorAdjustment<SwiftUI.Color>) -> SwiftUI.Color { SwiftUI.Color(self).adjusted(adjustment) }
}
