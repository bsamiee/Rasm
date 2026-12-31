public import Color
public import ColorUI
private import Containers
public import Foundation
internal import MemberwiseInit
public import SwiftUI
private import Synchronization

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

    var variesBeyondAppearance: Bool { source.variesBeyondAppearance || ground.variesBeyondAppearance }

    public func hash(into hasher: inout Hasher) { hasher.combine(name) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ColorToken: ShapeStyle { public func resolve(in environment: EnvironmentValues) -> SwiftUI.Color.ResolvedHDR { environment.resolvedPalette.drawn(self, in: environment).color.resolved } }

extension ResolvedPalette {
    private struct Request: Hashable {
        let revision: UInt64
        let token: ColorToken
    }

    private static let tokens = Mutex(BoundedCache<Request, (color: PerceptualColor, adjustment: Adjustment?, ground: PerceptualColor)>(capacity: 512))

    public subscript(token: ColorToken) -> PerceptualColor { drawn(token, in: appearance.environmentValues).color }

    public func adjustment(of token: ColorToken) -> Adjustment? { drawn(token, in: appearance.environmentValues).adjustment.flatMap { $0.isVisible ? $0 : nil } }

    func ground(of token: ColorToken) -> PerceptualColor { ground(of: token, in: appearance.environmentValues) }

    func ground(of token: ColorToken, in environment: EnvironmentValues) -> PerceptualColor { support(of: token.ground, on: .canvas, in: environment).resolved(in: self) ?? visibleCanvas }

    func requirement(of token: ColorToken) -> Contrast? { token.requirement?.promoted(for: promotion.preference, through: promotion.levels) }

    func drawn(_ token: ColorToken, in environment: EnvironmentValues) -> (color: PerceptualColor, adjustment: Adjustment?, ground: PerceptualColor) {
        func resolve() -> (color: PerceptualColor, adjustment: Adjustment?, ground: PerceptualColor) {
            let ground = self.ground(of: token, in: environment)
            let preferred = tokenOverrides[token.name] ?? color(of: token.source, on: ground, in: environment)
            let adjustment = requirement(of: token).map { required in
                let authored = preferred.composited(over: ground)
                let solution = authored.withContrast(required, against: [ground], view: viewing.corresponding)
                return Adjustment(authored: authored, solution: solution, requirement: required)
            }
            return (adjustment?.solution.color ?? preferred, adjustment, ground)
        }
        return token.variesBeyondAppearance ? resolve() : Self.tokens.value(forKey: Request(revision: revision, token: token), orInsert: resolve)
    }

    func support(of source: ColorToken.Source, on ground: SurfaceStyle.Ground, in environment: EnvironmentValues) -> SurfaceStyle.Ground {
        switch source {
        case .role(.canvas): .visible(visibleCanvas)
        case .ground: ground
        case .token(let token) where token.requirement == nil && tokenOverrides[token.name] == nil: support(of: token.source, on: ground, in: environment)
        case .native(_, let fallback) where !usesNativeColors: support(of: fallback, on: ground, in: environment)
        default: ground.compositing(color(of: source, on: ground.resolved(in: self) ?? visibleCanvas, in: environment), in: self)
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
            adjustment.applied(to: color(of: base, on: ground, in: environment), scheme: appearance.colorScheme, contrast: appearance.contrast, view: viewing.corresponding) { operand, use in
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

extension ColorToken.Source {
    fileprivate var variesBeyondAppearance: Bool {
        switch self {
        case .role, .hue, .ground: false
        case .token(let token): token.variesBeyondAppearance
        case .native: true
        case .fixed(let paint): paint.variesBeyondAppearance
        case .adjusted(let base, let adjustment): base.variesBeyondAppearance || adjustment.variesBeyondAppearance
        }
    }
}

extension ColorAdjustment where Source == ColorToken.Source {
    fileprivate var variesBeyondAppearance: Bool {
        switch self {
        case .mix(let other, _, _, _), .tint(let other, _, _): other.variesBeyondAppearance
        case .contrast(_, let ground, _, _, let backing): ground.variesBeyondAppearance || backing?.variesBeyondAppearance == true
        case .when(_, _, let adjustment): adjustment.variesBeyondAppearance
        case .sequence(let adjustments): adjustments.contains(where: \.variesBeyondAppearance)
        case .oklch: false
        }
    }
}
