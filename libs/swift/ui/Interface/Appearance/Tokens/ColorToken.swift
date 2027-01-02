public import Color
public import ColorUI
public import Foundation
internal import MemberwiseInit
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct ColorToken: Hashable, Sendable {
    public indirect enum Source: Hashable, Sendable {
        case role(SolvedColorScheme.Role)
        case token(ColorToken)
        case hue(Double, lightness: ClosedRange<Double> = 0.44...0.78, chroma: Double = 0.17)
        case ground
        case adjusted(Source, ColorAdjustment<Source>)
        case native(SwiftUI.Color, otherwise: Source)
        case fixed(AdaptiveColor)

        public static func tint(_ base: Self, opacity: Double, increasedContrast: Double? = nil) -> Self {
            .adjusted(base, .tint(over: .ground, opacity: opacity, increasedContrast: increasedContrast))
        }
    }

    public var name: String
    public var title: LocalizedStringResource? = nil
    public var source: Source
    public var ground: Source = .role(.canvas)
    public var requirement: Contrast? = .text

    public func hash(into hasher: inout Hasher) { hasher.combine(name) }
}

extension ColorToken: ShapeStyle { public func resolve(in environment: EnvironmentValues) -> SwiftUI.Color.ResolvedHDR { environment.resolvedPalette.drawn(self, in: environment).color.resolved } }

extension ResolvedPalette {
    public subscript(token: ColorToken) -> PerceptualColor { drawn(token, in: appearance.environmentValues).color }

    public func adjustment(of token: ColorToken) -> Adjustment? { drawn(token, in: appearance.environmentValues).adjustment.flatMap { $0.isVisible ? $0 : nil } }

    func ground(of token: ColorToken, in environment: EnvironmentValues? = nil) -> PerceptualColor {
        let environment = environment ?? appearance.environmentValues
        return support(of: token.ground, on: environment.surfaceGround, in: environment).resolved(in: self) ?? visibleCanvas
    }

    func requirement(of token: ColorToken) -> Contrast? { token.requirement.map(promoted) }

    func drawn(_ token: ColorToken, in environment: EnvironmentValues) -> (color: PerceptualColor, adjustment: Adjustment?, ground: PerceptualColor) {
        let ground = self.ground(of: token, in: environment)
        let preferred = tokenOverrides[token.name] ?? color(of: token.source, on: ground, in: environment)
        let adjustment = requirement(of: token).map { required in
            Adjustment(authored: preferred, solution: preferred.legible(on: ground, requirement: required, viewing: viewing), requirement: required)
        }
        return (adjustment?.solution.color ?? preferred, adjustment, ground)
    }

    func support(of source: ColorToken.Source, on ground: SurfaceStyle.Ground, in environment: EnvironmentValues) -> SurfaceStyle.Ground {
        switch source {
        case .role(.canvas): return .visible(visibleCanvas)
        case .ground: return ground
        case .token(let token) where token.requirement == nil && (ground == .canvas || token.ground == .role(.canvas)):
            let base = token.ground == .role(.canvas) ? ground : support(of: token.ground, on: ground, in: environment)
            return tokenOverrides[token.name].map { base.compositing($0, in: self) } ?? support(of: token.source, on: base, in: environment)
        case .native(_, let fallback) where !usesNativeColors: return support(of: fallback, on: ground, in: environment)
        case .role, .token, .native, .hue, .adjusted, .fixed: return ground.compositing(color(of: source, on: ground.resolved(in: self) ?? visibleCanvas, in: environment), in: self)
        }
    }

    private func color(of source: ColorToken.Source, on ground: PerceptualColor, in environment: EnvironmentValues) -> PerceptualColor {
        switch source {
        case .role(let role): self[role]
        case .token(let token): drawn(token, in: environment).color
        case .hue(let hue, let lightness, let chroma):
            PerceptualColor(oklch: .init(lightness: ColorScheme(on: ground) == .dark ? lightness.upperBound : lightness.lowerBound, chroma: chroma, hue: hue)).gamutMapped(to: .displayP3)
        case .ground: ground
        case .adjusted(let base, let adjustment):
            adjustment.applied(to: color(of: base, on: ground, in: environment), scheme: appearance.colorScheme, contrast: appearance.contrast, view: viewing.corresponding, promoting: promoted) {
                operand, use in
                switch use {
                case .paint: color(of: operand, on: ground, in: environment)
                case .support: support(of: operand, on: .visible(ground), in: environment).resolved(in: self) ?? ground
                }
            }
        case .native(let native, let otherwise): usesNativeColors ? PerceptualColor(resolved: native.resolvedHDR(in: environment)) : color(of: otherwise, on: ground, in: environment)
        case .fixed(let fixed): fixed.color(in: environment)
        }
    }
}
