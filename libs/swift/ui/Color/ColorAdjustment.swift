public import Color
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public enum ColorAdjustment<Source: Hashable & Sendable>: Hashable, Sendable {
    public enum Use: Sendable { case paint, support }

    case mix(with: Source, ratio: Double, in: PerceptualColor.Interpolation = .oklab, premultiplied: Bool = true)
    case opacity(Double, increasedContrast: Double? = nil)
    case composited(over: Source)
    case tint(over: Source, opacity: Double, increasedContrast: Double? = nil)
    case exposure(stops: Double)
    case headroom(Double?)
    case gamutMapped(to: Gamut, peak: Double = 1)
    case oklch(lightnessOffset: Double = 0, chromaScale: Double = 1, hueRotation: Double = 0, in: Gamut? = nil, peak: Double = 1)
    case simulate(ColorDeficiency)
    case daltonize(ColorDeficiency)
    case contrast(Contrast, against: Source, in: Gamut? = nil, toward: Contrast.Direction? = nil, backing: Source? = nil)
    indirect case when(ColorScheme, contrast: ColorSchemeContrast? = nil, Self)
    indirect case whenContrast(ColorSchemeContrast, Self)
    case sequence([Self])

    public func applied(
        to color: PerceptualColor, scheme: ColorScheme, contrast: ColorSchemeContrast, view: @escaping (PerceptualColor) -> PerceptualColor = \.self,
        promoting promote: ((Contrast) -> Contrast)? = nil, resolving resolve: (Source, Use) -> PerceptualColor
    ) -> PerceptualColor { changed(from: color, scheme: scheme, contrast: contrast, view: view, promoting: promote, resolving: resolve) ?? color }

    fileprivate func changed(
        from base: @autoclosure () -> PerceptualColor, scheme: ColorScheme, contrast: ColorSchemeContrast, view: @escaping (PerceptualColor) -> PerceptualColor,
        promoting promote: ((Contrast) -> Contrast)?, resolving resolve: (Source, Use) -> PerceptualColor
    ) -> PerceptualColor? {
        func opacity(_ standard: Double, _ increased: Double?) -> Double { contrast == .increased ? increased ?? standard : standard }
        func faded(_ color: PerceptualColor, by factor: Double) -> PerceptualColor { color.withAlpha(color.alpha * (factor > 0 ? min(factor, 1) : 0)) }

        func apply(_ previous: PerceptualColor?, _ adjustment: Self) -> PerceptualColor? {
            var color: PerceptualColor { previous ?? base() }
            return switch adjustment {
            case .mix(let other, let ratio, let space, let premultiplied): color.mixed(with: resolve(other, .paint), ratio: ratio, in: space, premultiplied: premultiplied)
            case .opacity(let factor, let increased): faded(color, by: opacity(factor, increased))
            case .composited(let ground): color.composited(over: resolve(ground, .paint))
            case .tint(let ground, let alpha, let increased): color.withAlpha(opacity(alpha, increased)).composited(over: resolve(ground, .paint))
            case .exposure(let stops): color.exposureAdjusted(stops: stops)
            case .headroom(let headroom): color.withHeadroom(headroom)
            case .gamutMapped(let gamut, let peak): color.gamutMapped(to: gamut, peak: peak)
            case .oklch(let offset, let scale, let rotation, let gamut, let peak):
                color.adjusted(in: gamut, peak: peak) { channels in
                    channels.lightness += offset
                    channels.chroma *= scale
                    channels.hue = channels.hue.map { hue in hue + rotation }
                }
            case .simulate(let deficiency): deficiency.simulate(color)
            case .daltonize(let deficiency): deficiency.daltonize(color)
            case .contrast(let minimum, let ground, let gamut, let direction, let backing):
                color.withContrast(
                    promote?(minimum) ?? minimum.promoted(for: Contrast.Preference(contrast)), against: [resolve(ground, backing == nil ? .support : .paint)], in: gamut, toward: direction,
                    backing: backing.map { source in resolve(source, .support) }, view: view
                ).color
            case .when(let appearance, let preference, let adjustment): scheme == appearance && (preference ?? contrast) == contrast ? apply(previous, adjustment) : previous
            case .whenContrast(let preference, let adjustment): preference == contrast ? apply(previous, adjustment) : previous
            case .sequence(let adjustments): adjustments.reduce(previous, apply)
            }
        }
        return apply(nil, self)
    }
}

private struct AdjustedColor: ShapeStyle, Hashable {
    let base: ColorSource
    let adjustment: ColorAdjustment<SwiftUI.Color>

    func resolve(in environment: EnvironmentValues) -> SwiftUI.Color.ResolvedHDR {
        let changed = adjustment.changed(from: base.sample(in: environment), scheme: environment.colorScheme, contrast: environment.colorSchemeContrast, view: \.self, promoting: nil) { source, _ in
            PerceptualColor(source, in: environment)
        }
        return changed?.resolved ?? base.resolve(in: environment)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ColorAdjustment where Source == SwiftUI.Color {
    private var isEmpty: Bool {
        switch self {
        case .sequence(let steps): steps.allSatisfy { $0.isEmpty }
        case .when(_, _, let step), .whenContrast(_, let step): step.isEmpty
        default: false
        }
    }

    fileprivate func applied<Base>(to base: Base, using source: (Base) -> ColorSource, original: (Base) -> Source) -> Source {
        isEmpty ? original(base) : Source(AdjustedColor(base: source(base), adjustment: self))
    }
}

extension SwiftUI.Color { public func adjusted(_ adjustment: ColorAdjustment<Self>) -> Self { adjustment.applied(to: self, using: ColorSource.init, original: \.self) } }

extension PerceptualColor { public func adjusted(_ adjustment: ColorAdjustment<SwiftUI.Color>) -> SwiftUI.Color { adjustment.applied(to: self, using: ColorSource.fixed, original: \.swiftUIColor) } }

extension ShapeStyle where Self: Hashable, Resolved == SwiftUI.Color.Resolved {
    public func adjusted(_ adjustment: ColorAdjustment<SwiftUI.Color>) -> SwiftUI.Color { adjustment.applied(to: SwiftUI.Color(self), using: ColorSource.style, original: \.self) }
}

extension ShapeStyle where Self: Hashable, Resolved == SwiftUI.Color.ResolvedHDR {
    public func adjusted(_ adjustment: ColorAdjustment<SwiftUI.Color>) -> SwiftUI.Color { adjustment.applied(to: SwiftUI.Color(self), using: ColorSource.style, original: \.self) }
}
