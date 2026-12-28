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

    public func hash(into hasher: inout Hasher) { hasher.combine(name) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ColorToken: ShapeStyle { public func resolve(in environment: EnvironmentValues) -> SwiftUI.Color.ResolvedHDR { environment.resolvedPalette[self].resolved } }

extension Palette {
    public subscript(token: ColorToken) -> AdaptiveColor {
        get { color(of: token) }
        set { self.tokenOverrides[token.name] = [.all: newValue] }
    }
}

extension ResolvedPalette {
    private struct Request: Hashable {
        let revision: UInt64
        let token: ColorToken
    }

    private static let tokens = Mutex(BoundedCache<Request, (color: PerceptualColor, adjustment: Adjustment?)>(capacity: 512))

    public subscript(token: ColorToken) -> PerceptualColor { drawn(token).color }

    public func adjustment(of token: ColorToken) -> Adjustment? { drawn(token).adjustment.flatMap { adjustment in adjustment.isVisible ? adjustment : nil } }

    func ground(of token: ColorToken) -> PerceptualColor { color(of: token.ground, on: self[.canvas]).composited(over: self[.canvas].withAlpha(1)) }

    func requirement(of token: ColorToken) -> Contrast? { token.requirement?.promoted(for: promotion.preference, through: promotion.levels) }

    private func drawn(_ token: ColorToken) -> (color: PerceptualColor, adjustment: Adjustment?) {
        Self.tokens.value(forKey: Request(revision: revision, token: token)) {
            let ground = self.ground(of: token)
            let preferred = tokenOverrides[token.name] ?? color(of: token.source, on: ground)
            let adjustment = requirement(of: token).map { required in
                let authored = preferred.composited(over: ground)
                return Adjustment(authored: authored, solution: authored.withContrast(required, against: [ground]), requirement: required)
            }
            return (adjustment?.solution.color ?? preferred, adjustment)
        }
    }

    private func color(of source: ColorToken.Source, on ground: PerceptualColor) -> PerceptualColor {
        switch source {
        case .role(let role): self[role]
        case .token(let token): self[token]
        case .hue(let hue, let lightness, let chroma):
            PerceptualColor(oklch: .init(lightness: ColorScheme(on: ground) == .dark ? lightness.upperBound : lightness.lowerBound, chroma: chroma, hue: hue)).gamutMapped(to: .displayP3)
        case .ground: ground
        case .adjusted(let base, let adjustment):
            adjustment.applied(to: color(of: base, on: ground), scheme: appearance.colorScheme, contrast: appearance.contrast) { source in color(of: source, on: ground) }
        case .native(let native, let otherwise): usesNativeColors ? PerceptualColor(resolved: native.resolvedHDR(in: appearance.environmentValues)) : color(of: otherwise, on: ground)
        case .fixed(let fixed): fixed.color(for: appearance)
        }
    }
}
